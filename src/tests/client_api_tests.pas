program client_api_tests;
(*
  Exercises PasClaw.Client.Api against a LIVE gateway -- the shared client the
  FireMonkey desktop (desktop/) and Studio drive the gateway through. Point it
  at a running server:

    PASCLAW_TEST_GATEWAY=http://127.0.0.1:8088 build/client_api_tests

  Skips (exit 0) when that variable is unset, so `make test` on a machine with
  no gateway running stays green. The FMX client itself needs Delphi and is
  not compiled here; this covers the half of it that isn't UI.
*)
{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF FPC}{$IFDEF UNIX}
  cthreads,   { Indy uses TThread; FPC/Linux needs the pthreads driver first }
  {$ENDIF}{$ENDIF}
  SysUtils, PasClaw.Client.Api;

var Failures: Integer = 0;

type
  { Catches OnTrace so the assertions can look at what was reported. A class
    because the callback is a method pointer. }
  TTracer = class
  public
    Count: Integer;
    LastOrigin, LastMethod, LastPath, LastNote: string;
    LastStatus, LastMillis: Integer;
    procedure Note(const Origin, Method, Path: string;
      Status, Millis: Integer; const ANote: string);
  end;

procedure TTracer.Note(const Origin, Method, Path: string;
  Status, Millis: Integer; const ANote: string);
begin
  Inc(Count);
  LastOrigin := Origin;
  LastMethod := Method;
  LastPath   := Path;
  LastStatus := Status;
  LastMillis := Millis;
  LastNote   := ANote;
end;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Inc(Failures);
end;

procedure ExpectTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

procedure ExpectStr(const Got, Want, Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' -- got "' + Got + '", want "' + Want + '"');
end;

procedure ExpectInt(Got, Want: Integer; const Msg: string);
begin
  if Got <> Want then
    Fail_(Msg + ' -- got ' + IntToStr(Got) + ', want ' + IntToStr(Want));
end;

var
  C: TPasClawClient;
  Base, Ver, Slug, TaskId, Val, Visible: string;
  Blocks: TUIBlocks;
  WS: TWorkspaceRows;
  PR: TProjectRows;
  TR: TTaskRows;
  P: TProjectRow;
  A: TAppRow;
  Iso: Boolean;
  Origin, TokenBase: string;
  C2: TPasClawClient;
  NY: TNeedsYou;
  Err: string;
  Ev: TDesktopEvent;
  I: Integer;
  Found: Boolean;
  Dir: TDirListing;
  Run: TRunRow;
  PageId: string;
  PG: TPageRows;
  Cur, Cnt: Integer;
  Sess: TSessionRows;
  Raw: TBytes;
  Total: Int64;
  Tracer: TTracer;
  Msgs: TChatMessages;
begin
  { ---- UI block parsing: pure string work, so it runs with no gateway ---- }
  { The happy path: prose around a wizard block. }
  ParseUIBlocks(
    'Here is the plan.'#10#10 +
    '```pasclaw-ui'#10 +
    '{"ui":"wizard","title":"Plan","steps":[' +
    '{"title":"One","body":"first"},{"title":"Two","body":"second"}]}'#10 +
    '```'#10#10 +
    'Tell me if it is wrong.',
    Visible, Blocks);
  ExpectInt(Length(Blocks), 1, 'one block recognised');
  ExpectTrue(Blocks[0].Kind = ubWizard, 'recognised as a wizard');
  ExpectStr(Blocks[0].Title, 'Plan', 'title parsed');
  ExpectInt(Length(Blocks[0].Steps), 2, 'both steps parsed');
  ExpectStr(Blocks[0].Steps[1].Title, 'Two', 'step order preserved');
  ExpectTrue(Pos('Here is the plan', Visible) > 0, 'prose before survives');
  ExpectTrue(Pos('Tell me if it is wrong', Visible) > 0, 'prose after survives');
  ExpectTrue(Pos('pasclaw-ui', Visible) = 0, 'the block itself is removed');

  { A question with buttons. }
  ParseUIBlocks(
    '```pasclaw-ui'#10 +
    '{"ui":"ask","text":"IMAP or Gmail?","buttons":[' +
    '{"label":"IMAP","value":"IMAP"},{"label":"Gmail API","value":"Gmail API"}]}'#10 +
    '```',
    Visible, Blocks);
  ExpectInt(Length(Blocks), 1, 'ask block recognised');
  ExpectTrue(Blocks[0].Kind = ubAsk, 'kind is ask');
  ExpectInt(Length(Blocks[0].Buttons), 2, 'both buttons parsed');
  ExpectStr(Blocks[0].Buttons[1].Caption, 'Gmail API', 'button label parsed');
  ExpectStr(Blocks[0].Kind_, 'ask', 'icon kind defaults to ask');

  { ---- the fail-safe rules: an answer must never disappear ---- }
  { Malformed JSON stays visible rather than vanishing. }
  ParseUIBlocks('before'#10'```pasclaw-ui'#10'{not json'#10'```'#10'after',
                Visible, Blocks);
  ExpectInt(Length(Blocks), 0, 'malformed block is not rendered');
  ExpectTrue(Pos('not json', Visible) > 0, 'and is left in the visible text');
  ExpectTrue(Pos('before', Visible) > 0, 'with its surroundings intact');
  ExpectTrue(Pos('after', Visible) > 0, 'on both sides');

  { An unterminated fence must not swallow the rest of the reply. }
  ParseUIBlocks('keep me'#10'```pasclaw-ui'#10'{"ui":"wizard"}', Visible, Blocks);
  ExpectInt(Length(Blocks), 0, 'unterminated block is not rendered');
  ExpectTrue(Pos('keep me', Visible) > 0, 'and the reply before it survives');

  { An unknown ui type is not our business -- leave it alone. }
  ParseUIBlocks('```pasclaw-ui'#10'{"ui":"hologram"}'#10'```', Visible, Blocks);
  ExpectInt(Length(Blocks), 0, 'unknown ui type ignored');
  ExpectTrue(Pos('hologram', Visible) > 0, 'and left visible');

  { A wizard with no steps would render an empty window; refuse it. }
  ParseUIBlocks('```pasclaw-ui'#10'{"ui":"wizard","steps":[]}'#10'```', Visible, Blocks);
  ExpectInt(Length(Blocks), 0, 'a stepless wizard is refused');

  { A message with no buttons gets one, so it can be dismissed. }
  ParseUIBlocks('```pasclaw-ui'#10'{"ui":"message","text":"done"}'#10'```',
                Visible, Blocks);
  ExpectInt(Length(Blocks), 1, 'message recognised');
  ExpectInt(Length(Blocks[0].Buttons), 1, 'a dismiss button is supplied');

  { Plain prose is returned untouched -- the common case must cost nothing. }
  ParseUIBlocks('just an ordinary answer', Visible, Blocks);
  ExpectInt(Length(Blocks), 0, 'no blocks in plain prose');
  ExpectStr(Visible, 'just an ordinary answer', 'text returned verbatim');

  { Two blocks in one reply. }
  ParseUIBlocks(
    '```pasclaw-ui'#10'{"ui":"message","text":"a"}'#10'```'#10 +
    'middle'#10 +
    '```pasclaw-ui'#10'{"ui":"message","text":"b"}'#10'```',
    Visible, Blocks);
  ExpectInt(Length(Blocks), 2, 'both blocks recognised');
  ExpectTrue(Pos('middle', Visible) > 0, 'text between them survives');

  { ---- chat message decoding: also pure, also no gateway needed ---- }
  (* The bug this guards: a hand-rolled scanner that knew \n and \" but not
     \uXXXX turned every accented letter and dash in a reopened conversation
     into literal escape text. Model prose is full of both. *)
  Msgs := ParseChatMessages(
    '[{"role":"user","content":"caf\u00e9 \u2014 na\u00efve"},' +
    '{"role":"assistant","content":"line1\nline2 \"quoted\" back\\slash"}]');
  ExpectInt(Length(Msgs), 2, 'both messages decoded');
  ExpectStr(Msgs[0].Role, 'user', 'role decoded');
  ExpectTrue(Pos('\u', Msgs[0].Content) = 0,
             'no escape sequence survives into the text');
  ExpectTrue(Pos('caf', Msgs[0].Content) = 1, 'and the text starts as written');
  ExpectTrue(Pos(#10, Msgs[1].Content) > 0, 'a newline is a newline');
  ExpectTrue(Pos('"quoted"', Msgs[1].Content) > 0, 'quotes are unescaped');
  ExpectTrue(Pos('back\slash', Msgs[1].Content) > 0, 'and so are backslashes');

  { Malformed input yields nothing rather than raising: one odd session must
    not stop a window from opening. }
  ExpectInt(Length(ParseChatMessages('[{"role":')), 0, 'truncated array is empty');
  ExpectInt(Length(ParseChatMessages('')), 0, 'empty input is empty');
  ExpectInt(Length(ParseChatMessages('[]')), 0, 'empty array is empty');

  { Where an app window loads its page from: the web desktop's appURL. }
  ExpectTrue(AppsOriginOk('http://127.0.0.1:8081'), 'an apps origin');
  ExpectTrue(AppsOriginOk('https://apps.example.com'), 'an https apps origin');
  ExpectTrue(not AppsOriginOk('http://x/apps'), 'an origin with a path is not one');
  ExpectTrue(not AppsOriginOk('http://'), 'nor one with no host');
  ExpectTrue(not AppsOriginOk('javascript:x'), 'nor another scheme');
  ExpectTrue(not AppsOriginOk(''), 'nor nothing');
  ExpectStr(AppPageURL('http://127.0.0.1:18790/', '', 'mail', '/apps/mail/'),
    'http://127.0.0.1:18790/apps/mail/', 'on the gateway, its slash once');
  ExpectStr(AppPageURL('http://g', 'http://a:8081', 'mail',
    '/apps/mail/~0123456789abcdef0123456789abcdef/'),
    'http://a:8081/apps/mail/~0123456789abcdef0123456789abcdef/',
    'a keyed url, on the apps origin');
  ExpectStr(AppPageURL('http://g', '', 'mail', 'http://evil/'), 'http://g/apps/mail/',
    'a manifest url elsewhere is ignored');
  ExpectStr(AppPageURL('http://g', '', 'mail', '/apps/mail/~XYZ/'), 'http://g/apps/mail/',
    'a malformed key is ignored');
  ExpectStr(AppPageURL('http://g', '', 'mail', '/apps/mail/~0123456789ABCDEF0123456789abcdef/'),
    'http://g/apps/mail/', 'a key in capitals is ignored');
  ExpectStr(AppPageURL('http://g', '', 'mail', '/apps/mail/index.html'), 'http://g/apps/mail/',
    'more than the app''s root is ignored');
  ExpectStr(AppPageURL('http://g', '', 'mail', '/apps/m~x/'), 'http://g/apps/mail/',
    'a ~ in the name is ignored');
  ExpectStr(AppPageURL('http://g', 'http://a/x', 'mail', ''), 'http://g/apps/mail/',
    'a malformed apps origin falls back to the gateway');
  ExpectStr(AppReloadURL('http://g/apps/mail/', 42), 'http://g/apps/mail/?t=42',
    'a fresh address for a reload');
  ExpectStr(AppReloadURL('http://g/apps/mail/?x=1', 42), 'http://g/apps/mail/?x=1&t=42',
    'one that already has a query');

  { ---- needs you, decoded ---- }
  NY := ParseNeedsYou(
    '{"decisions":[{"id":"D0003","kind":"rule","asked_by":"lead",' +
    '"question":"Hold submits to this check?","choices":["approve","decline"],' +
    '"project":"mail","task":"T0002","payload":{"script":"make test"}}],' +
    '"reviews":[{"id":"T0004","project":"notes","title":"Search box",' +
    '"submitted_by":"builder","evidence":"ran it","criteria":"finds a note",' +
    '"status":"review"}]}',
    '{"pending":[{"id":"ask-0A1B2C-1","session":"s1","tool":"write_file",' +
    '"resource":"notes.md","args":"{}","reason":"write rules ask"}]}');
  ExpectInt(NeedsYouCount(NY), 3, 'one of each needs you');
  if Length(NY.Decisions) = 1 then
  begin
    ExpectStr(NY.Decisions[0].Id, 'D0003', 'the decision''s id');
    ExpectStr(NY.Decisions[0].AskedBy, 'lead', 'who asked');
    ExpectInt(Length(NY.Decisions[0].Choices), 2, 'its choices');
    if Length(NY.Decisions[0].Choices) = 2 then
      ExpectStr(NY.Decisions[0].Choices[1], 'decline', 'as written');
    ExpectStr(NY.Decisions[0].Script, 'make test', 'a proposed rule''s check');
    ExpectStr(NY.Decisions[0].Task, 'T0002', 'the task it holds up');
  end;
  if Length(NY.Reviews) = 1 then
  begin
    ExpectStr(NY.Reviews[0].Project, 'notes', 'the review''s project');
    ExpectStr(NY.Reviews[0].Evidence, 'ran it', 'its evidence');
    ExpectStr(NY.Reviews[0].Criteria, 'finds a note', 'its criteria');
  end;
  if Length(NY.Asks) = 1 then
  begin
    ExpectStr(NY.Asks[0].Id, 'ask-0A1B2C-1', 'the ask''s id');
    ExpectStr(NY.Asks[0].Reason, 'write rules ask', 'why it is held');
  end;
  ExpectInt(NeedsYouCount(ParseNeedsYou('', 'not json')), 0,
    'bodies that are empty or not JSON need nothing');
  ExpectStr(AskSummary('write_file', 'notes.md', '{"path":"notes.md"}'),
    'write_file: notes.md', 'a held call with a resource names it');
  ExpectStr(AskSummary('task', '', '{"action":"create","title":"Add a search box"}'),
    'task: create, title Add a search box', 'one without is told by its arguments');
  ExpectStr(AskSummary('desktop', '',
    '{"actions":[{"do":"team_up","brief":"a notes app"},{"do":"tile"}]}'),
    'desktop: team_up a notes app, tile', 'and by the actions it would take');
  ExpectStr(AskSummary('agent', '', '{"text":"' + StringOfChar('x', 100) + '"}'),
    'agent: text ' + StringOfChar('x', 80), 'a long argument is cut');
  ExpectStr(AskSummary('agent', '', '{"text":"' + StringOfChar('x', 79) + #$C3#$A9 + '"}'),
    'agent: text ' + StringOfChar('x', 79), 'never in the middle of a character');
  ExpectStr(AskSummary('task', '', '{"action":'), 'task: (no details)',
    'arguments cut off mid-JSON say so');
  ExpectTrue(ParseDesktopEvent('{"type":"permission_request","ask":{"id":"ask-01-2",' +
    '"tool":"write_file","resource":"notes.md","args":"{}"}}', Ev),
    'a held call''s event decodes');
  ExpectStr(Ev.Id, 'ask-01-2', 'with the ask''s id');
  ExpectStr(Ev.Line, 'write_file: notes.md', 'and what the call would do');
  ExpectTrue(ParseDesktopEvent('{"type":"decision","id":"D0004","status":"open"}', Ev) and
    (Ev.Id = 'D0004') and (Ev.Status = 'open'), 'a decision''s event decodes');
  ExpectTrue(ParseDesktopEvent('{"type":"app","project":"mail","state":"exited"}', Ev) and
    (Ev.Status = 'exited'), 'an app event''s state is its status');
  ExpectTrue(not ParseDesktopEvent('not json', Ev), 'a payload that is not JSON is skipped');

  Base := GetEnvironmentVariable('PASCLAW_TEST_GATEWAY');
  if Trim(Base) = '' then
  begin
    WriteLn('client_api_tests: UI parsing OK; live half skipped ' +
            '(set PASCLAW_TEST_GATEWAY to run it)');
    if Failures > 0 then Halt(1);
    Halt(0);
  end;

  C := TPasClawClient.Create(Base);
  try
    ExpectTrue(C.Ping(Ver), 'gateway reachable at ' + Base);

    WS := C.Workspaces;
    ExpectTrue(Length(WS) >= 1, 'at least one workspace');
    Found := False;
    for I := 0 to High(WS) do
      if WS[I].Active then Found := True;
    ExpectTrue(Found, 'one workspace is active');

    Slug := C.CreateProject('Client Api Test');
    ExpectTrue(Slug = 'client-api-test', 'project created with the expected slug');

    PR := C.Projects;
    Found := False;
    for I := 0 to High(PR) do
      if PR[I].Name = Slug then Found := True;
    ExpectTrue(Found, 'project appears in the list');

    ExpectTrue(C.Project(Slug, P), 'project loads individually');
    ExpectTrue(P.Title = 'Client Api Test', 'title round-trips');

    TaskId := C.CreateTask(Slug, 'Do the thing');
    ExpectTrue(TaskId = 'T0001', 'task created');
    TR := C.Tasks(Slug);
    ExpectTrue((Length(TR) = 1) and (TR[0].Title = 'Do the thing'), 'task listed');
    ExpectTrue(C.UpdateTaskStatus(Slug, TaskId, 'active'), 'task status updated');
    TR := C.Tasks(Slug);
    ExpectTrue((Length(TR) = 1) and (TR[0].Status = 'active'), 'status persisted');

    ExpectTrue(C.App(Slug, A), 'app manifest reads');
    ExpectTrue(not A.Exists, 'a fresh project has no app');

    ExpectTrue(C.StateSet(Slug, 'k', 'hello'), 'state set');
    ExpectTrue(C.StateGet(Slug, 'k', Val) and (Val = 'hello'), 'state round-trips');
    ExpectTrue(not C.StateGet(Slug, 'nope', Val), 'unset key reports missing');

    ExpectTrue(C.AppURL(Slug) = Base + '/apps/' + Slug + '/', 'app URL composed');
    ExpectTrue(C.DesktopConfig(Iso, Origin), 'the desktop config reads');
    ExpectTrue(not Iso and (Origin = ''),
               'a gateway without --apps-port has no apps origin');
    ExpectTrue(not C.AppPageNeedsToken(Base + '/apps/' + Slug + '/'),
               'a gateway without a token serves app pages to a window without one');

    { A gateway with a token: the client reads it with the token, and an app
      page asked for without one is refused -- the desktop says so instead
      of opening a window onto a 401. }
    TokenBase := GetEnvironmentVariable('PASCLAW_TEST_TOKEN_GATEWAY');
    if TokenBase <> '' then
    begin
      C2 := TPasClawClient.Create(TokenBase);
      try
        C2.Token := GetEnvironmentVariable('PASCLAW_TEST_TOKEN');
        ExpectTrue(C2.DesktopConfig(Iso, Origin), 'the token gateway''s config reads');
        ExpectTrue(C2.AppPageNeedsToken(TokenBase + '/apps/' + Slug + '/'),
                   'its app pages want the token a window cannot send');
      finally
        C2.Free;
      end;
    end;
    ExpectTrue(C.PageURL('P0001') = Base + '/pages/P0001/', 'page URL composed');

    { ---------------------------------------------- needs you -------- }
    (* The Makefile seeds two open decisions: D0001 "Ship it?" (yes / no)
       and D0002, which takes free text. A review can't be made over HTTP
       (a task enters review only by an agent submitting it), so the
       verdict is checked by its refusal. *)
    NY := C.NeedsYou;
    ExpectInt(Length(NY.Decisions), 2, 'the seeded decisions need you');
    ExpectInt(Length(NY.Asks), 0, 'and no tool call is held');
    if Length(NY.Decisions) = 2 then
    begin
      ExpectStr(NY.Decisions[0].Question, 'Ship it?', 'oldest first');
      ExpectInt(Length(NY.Decisions[0].Choices), 2, 'with its choices');
      ExpectInt(Length(NY.Decisions[1].Choices), 0, 'a free-text one has none');
    end;
    ExpectTrue(not C.AnswerDecision('D0001', 'maybe', Err) and
               (Pos('asks for one of', Err) > 0),
               'an answer outside the choices is refused with the choices');
    ExpectTrue(C.AnswerDecision('D0001', 'yes', Err), 'a choice answers it: ' + Err);
    ExpectTrue(not C.AnswerDecision('D0001', 'no', Err) and
               (Pos('already answered', Err) > 0), 'and only once');
    ExpectTrue(C.AnswerDecision('D0002', 'Mercury', Err), 'free text answers the other: ' + Err);
    ExpectInt(NeedsYouCount(C.NeedsYou), 0, 'answered decisions no longer need you');
    ExpectTrue(not C.AnswerAsk('ask-000000-1', 'allow', Err) and
               (Pos('no pending permission request', Err) > 0),
               'an ask nobody holds is refused');
    ExpectTrue(not C.AnswerAsk('ask-000000-1', 'maybe', Err) and (Err <> ''),
               'an answer that is not allow, session or deny is refused');
    ExpectTrue(not C.GiveVerdict(Slug, TaskId, True, '', Err) and (Err <> ''),
               'a verdict on a task that is not in review is refused');
    ExpectTrue(not C.GiveVerdict(Slug, TaskId, False, '', Err) and
               (Pos('reason', Err) > 0), 'a reject needs a reason');

    { ------------------------------------------------- files -------- }
    (* The File Manager's whole backing. Sandbox-checked and
       secret-filtered server-side, so the client shows exactly what the
       operator surface will show and cannot be talked into more. *)
    ExpectTrue(C.ListDir('', Dir), 'the default directory lists');
    ExpectTrue(Dir.Path <> '', 'and reports where it landed');
    Found := False;
    for I := 0 to High(Dir.Rows) do
      if Dir.Rows[I].Name = 'projects' then Found := True;
    ExpectTrue(Found, 'the workspace listing has projects/');
    Found := False;
    for I := 0 to High(Dir.Rows) do
      if Dir.Rows[I].Name = 'config.json' then Found := True;
    ExpectTrue(not Found, 'and never a secret-bearing file');
    ExpectTrue(C.ListDir(Dir.Path + '/projects', Dir), 'a subdirectory lists');

    { ------------------------------------------------- desktop state -- }
    (* Per workspace, on the gateway. Both desktops read the same document,
       so a layout arranged in one opens in the other. *)
    ExpectTrue(C.SetDesktopState('{"v":1,"windows":[{"fn":"library"}]}'),
               'desktop state saves');
    ExpectTrue(Pos('library', C.DesktopState) > 0, 'and reads back');
    ExpectTrue(not C.SetDesktopState('{"v":1,'), 'malformed state is refused');
    ExpectTrue(Pos('library', C.DesktopState) > 0,
               'and the good state survives the bad write');

    (* Naming the desktop. Paging desks is "save here, switch there", and
       "here" stops being current the moment the switch lands -- a save that
       says only "current" can therefore write the wrong layout onto the
       wrong desk and lose the arrangement. These four assertions are the
       whole reason the addressed form exists. *)
    ExpectTrue(C.Desktops(Cur, Cnt), 'the pager reports itself');
    ExpectTrue((Cur = 1) and (Cnt >= 1), 'starting on desktop 1');
    ExpectTrue(C.SetDesktopStateFor(1, '{"v":1,"windows":[{"fn":"files"}]}'),
               'desktop 1 saves by number');
    ExpectTrue(C.SwitchDesktop(2, Cur, Cnt), 'switch to desktop 2');
    ExpectTrue(Cur = 2, 'the switch reports where it landed');
    { The bug this guards: writing "the current layout" AFTER the switch. }
    ExpectTrue(C.SetDesktopStateFor(1, '{"v":1,"windows":[{"fn":"library"}]}'),
               'desktop 1 is still addressable from desktop 2');
    ExpectTrue(Pos('files', C.DesktopState) = 0,
               'and desktop 2 did not inherit desktop 1''s windows');
    ExpectTrue(Pos('library', C.DesktopStateFor(1)) > 0,
               'desktop 1 kept what was written to it by number');
    ExpectTrue(C.SwitchDesktop(1, Cur, Cnt), 'switch back');
    ExpectTrue(Pos('library', C.DesktopState) > 0,
               'and the arrangement is there on return');

    { -------------------------------------------------- request trace -- }
    (* The Log window's client-side half. This is the part the gateway's own
       log cannot supply: what a given WINDOW asked for, whatever the
       server's log level is set to. *)
    Tracer := TTracer.Create;
    try
      C.OnTrace := Tracer.Note;
      SetClientContext('Library');
      C.Projects;
      ExpectTrue(Tracer.Count = 1, 'a call is traced exactly once');
      ExpectStr(Tracer.LastOrigin, 'Library',
                'and carries the context it was made under');
      ExpectStr(Tracer.LastMethod, 'GET', 'with its method');
      ExpectTrue(Pos('/v1/projects', Tracer.LastPath) = 1, 'and its path');
      ExpectInt(Tracer.LastStatus, 200, 'and the status it got back');

      { A failure is the case most worth seeing, so it must trace too --
        even though the call raises and the caller may swallow it. }
      SetClientContext('Files');
      try
        C.Project('no-such-project-here', P);
      except
        { expected }
      end;
      ExpectTrue(Tracer.Count = 2, 'a failed call is traced as well');
      ExpectStr(Tracer.LastOrigin, 'Files', 'under its own context');
      ExpectTrue(Tracer.LastStatus <> 200, 'and does not claim success');

      SetClientContext('');
      C.OnTrace := nil;
    finally
      Tracer.Free;
    end;

    { ------------------------------------------------------- sessions -- }
    { Empty is a fine answer on a fresh home; the contract is that it
      returns a list rather than throwing. }
    Sess := C.Sessions;
    ExpectTrue(Length(Sess) >= 0, 'sessions list');

    { ----------------------------------------------------- raw bytes --- }
    (* The hex viewer's feed. A text file is bytes too, so this is testable
      without inventing a binary one. *)
    ExpectTrue(C.PeekFile(Dir.WorkspaceRoot + '/PLAN.md', 0, 16,
                          Raw, Total) or (C.LastError <> ''),
               'peek either returns bytes or says why not');
    ExpectTrue(C.SetDesktopState('{"v":1,"windows":[]}'), 'state resets');

    { ------------------------------------------------ pages + promote -- }
    ExpectTrue(C.CreatePageOfKind('client api page', pkeReport, PageId) or
               (PageId = ''),
               'a page request either lands or fails cleanly');
    if PageId <> '' then
    begin
      ExpectTrue(C.PromotePage(PageId, Val), 'a page promotes to a project');
      ExpectTrue(Val <> '', 'and names the project it became');
      { The page is a record of an answer at a time -- promotion copies it
        and must leave it in the history. }
      Found := False;
      PG := C.Pages;
      for I := 0 to High(PG) do
        if PG[I].Id = PageId then Found := True;
      ExpectTrue(Found, 'and the page is still there afterwards');
      C.DeleteProject(Val);
    end;

    { ------------------------------------------------- process apps ---- }
    { No app on this project, so the run surface must say so rather than
      starting something. }
    ExpectTrue(not C.RunApp(Slug, Run, Val), 'running an appless project fails');
    ExpectTrue(Val <> '', 'with a reason: ' + Val);

    ExpectTrue(C.DeleteProject(Slug), 'project deleted');
    ExpectTrue(not C.Project(Slug, P), 'deleted project is gone');
  finally
    C.Free;
  end;

  if Failures = 0 then
    WriteLn('client_api_tests: OK')
  else
  begin
    WriteLn('client_api_tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
end.
