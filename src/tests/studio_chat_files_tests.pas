program studio_chat_files_tests;
(*
  Studio's composer files and its New app / Projects, the FMX-free halves
  (studio/PasclawChatFiles.pas, studio/PasclawProjects.pas):

    - a file picked, dropped or pasted: a text file inlined, a binary one
      to upload, a text file too big to inline to upload as text/plain,
      one over the upload cap refused with the web's words, one that is
      not there refused; a pasted image's temp file uploaded under its
      pasted name and type;
    - a long text paste as an attachment (the web's 1500 characters), cut
      at the inline limit with the web's line;
    - the chips' lines and hints, the summary, Send's three answers (now,
      wait for the uploads, refuse while one failed) and what the status
      line says, the message the items make (the blocks the web writes);
    - the upload's address (UTF-8, percent-encoded) and the folder a chat
      with no id uploads into;
    - New app's checks, its body and its answer; the projects list's rows;
    - a project's conversation id both ways, the project turn's body (only
      the system and the new message, session_context, the title, the
      system field, session_rewind), and the rewind rule's cases;
    - END TO END, when STUDIO_FILES_GW is set (make
      test-studio-chat-files starts a gateway with a token): the tray's
      uploader posts to /v1/uploads with the bearer token, off this thread,
      reports progress and lands the bytes at uploads/<chat>/<name>; the
      same upload without the token is refused, and says why; a name with
      non-ASCII letters lands under that name; a cancelled upload reports
      nothing; New app's body makes a project the list then shows, and its
      conversation reads as empty before its first turn.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, PasClaw.Client.Attach, PasclawChatFiles, PasclawProjects,
  PasClaw.Client.Api, PasClaw.JSON, IdHTTP;

var
  Fails: Integer = 0;
  Checks: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  Inc(Checks);
  if not Cond then
  begin
    Inc(Fails);
    WriteLn('FAIL: ', Msg);
  end;
end;

function TempDir: string;
begin
  Result := IncludeTrailingPathDelimiter(GetTempDir(False)) +
    'studio-chat-files-' + IntToStr(GetProcessID);
  ForceDirectories(Result);
end;

procedure WriteBytes(const FileName: string; const B: TBytes);
var
  F: TFileStream;
begin
  F := TFileStream.Create(FileName, fmCreate);
  try
    if Length(B) > 0 then
      F.WriteBuffer(B[0], Length(B));
  finally
    F.Free;
  end;
end;

procedure WriteText(const FileName, S: string);
var
  B: TBytes;
  I: Integer;
begin
  SetLength(B, Length(S));
  for I := 1 to Length(S) do
    B[I - 1] := Ord(S[I]);
  WriteBytes(FileName, B);
end;

function Repeated(const S: string; N: Integer): string;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to N do
    Result := Result + S;
end;

const
  DOT = ' ' + #$C2#$B7 + ' ';

procedure TestTray;
var
  D, F: string;
  It: TTrayItem;
  Up: Boolean;
  B: TBytes;
  I: Integer;
  Items: TTrayItems;
  Msg: string;
  Big: TFileStream;
begin
  D := TempDir;

  { a text file goes with the message }
  F := D + PathDelim + 'notes.txt';
  WriteText(F, 'one' + #10 + 'two' + #10);
  It := TrayFromFile(1, F, '', Up);
  Check(not Up, 'a text file is not uploaded');
  Check(It.State = atText, 'a text file is inlined');
  Check(It.Content = 'one' + #10 + 'two' + #10, 'with its text: ' + It.Content);
  Check(It.Name = 'notes.txt', 'under its own name');
  Check(TraySub(It) = '3 lines' + DOT + '8 B', 'its chip line: ' + TraySub(It));
  Check(TrayKind(It) = 'text', 'a text badge: ' + TrayKind(It));

  { a binary file is uploaded }
  F := D + PathDelim + 'clip.png';
  SetLength(B, 2048);
  for I := 0 to High(B) do
    B[I] := I mod 251;
  B[0] := $89; B[1] := Ord('P'); B[2] := Ord('N'); B[3] := Ord('G'); B[4] := 0;
  WriteBytes(F, B);
  It := TrayFromFile(2, F, '', Up);
  Check(Up, 'a picture is uploaded');
  Check(It.State = atUploading, 'and starts as uploading');
  Check(It.Mime = 'image/png', 'named image/png: ' + It.Mime);
  Check(TraySub(It) = 'Uploading 0%', 'its chip says so: ' + TraySub(It));
  Check(TrayKind(It) = 'image', 'an image badge');

  { a text file with no extension, by its bytes }
  F := D + PathDelim + 'Makefile';
  WriteText(F, 'all:' + #10 + #9 + 'echo hi' + #10);
  It := TrayFromFile(3, F, '', Up);
  Check((not Up) and (It.State = atText), 'a Makefile is text by its bytes');

  { a .txt full of NULs is binary }
  F := D + PathDelim + 'nul.txt';
  SetLength(B, 64);
  FillChar(B[0], 64, 0);
  WriteBytes(F, B);
  It := TrayFromFile(4, F, '', Up);
  Check(Up, 'a .txt of NULs is uploaded, not inlined');

  { text too big to inline is uploaded, as text/plain }
  F := D + PathDelim + 'big.log';
  WriteText(F, Repeated(Repeated('x', 1023) + #10, 300));
  It := TrayFromFile(5, F, '', Up);
  Check(Up, 'a 300 KB log goes to the workspace');
  Check(It.Mime = 'text/plain', 'as text/plain: ' + It.Mime);

  { over the upload cap: refused with the web's words }
  F := D + PathDelim + 'huge.bin';
  Big := TFileStream.Create(F, fmCreate);
  try
    Big.Size := AttachUploadMax + 1;
  finally
    Big.Free;
  end;
  It := TrayFromFile(6, F, '', Up);
  Check(not Up, 'a file over 64 MB is not uploaded');
  Check(It.State = atError, 'it is an error chip');
  Check(It.Err = 'Too large (64.0 MB) -- the limit is 64.0 MB', 'saying so: ' + It.Err);
  Check(TraySub(It) = It.Err, 'on its chip');
  DeleteFile(F);

  { gone }
  It := TrayFromFile(7, D + PathDelim + 'missing.bin', '', Up);
  Check((not Up) and (It.State = atError) and (It.Err = 'Could not read the file'),
    'a file that is not there: ' + It.Err);

  { a pasted image: Studio's temp file, uploaded under its pasted name }
  F := D + PathDelim + 'paste-tmp-1.png';
  WriteBytes(F, B);
  It := TrayFromFile(8, F, PastedName(3, 'png'), Up);
  Check(Up and (It.Name = 'pasted-3.png') and (It.Mime = 'image/png'),
    'a pasted image goes up as pasted-3.png, image/png: ' + It.Name + ' ' + It.Mime);

  { a long paste is an attachment; a short one is typing }
  Check(not PasteTextIsFile(Repeated('a', 1500)), '1500 characters is typing');
  Check(PasteTextIsFile(Repeated('a', 1501)), '1501 is a file');
  It := TrayFromText(9, PastedName(1, 'txt'), 'hello');
  Check((It.State = atText) and (It.Name = 'pasted-1.txt') and (It.Size = 5),
    'a text attachment');
  It := TrayFromText(10, 'x.txt', Repeated('y', AttachInlineMax + 10));
  Check(Length(It.Content) = AttachInlineMax + Length(#10 + #$E2#$80#$A6 + '(truncated)'),
    'cut at the inline limit');
  Check(Copy(It.Content, Length(It.Content) - 10, 11) = '(truncated)',
    'with the web''s line at the end');

  { the tray as a whole }
  SetLength(Items, 3);
  Items[0] := TrayFromText(1, 'a.txt', 'A');
  Items[1] := TrayFromFile(2, D + PathDelim + 'clip.png', '', Up);
  Items[2] := TrayFromText(3, 'c.txt', 'C');
  Check(TrayIndexOf(Items, 2) = 1, 'found by id');
  Check(TrayIndexOf(Items, 99) = -1, 'an id that is not there');
  Check(TrayBusy(Items) and not TrayFailed(Items), 'busy while one uploads');
  Check(TraySendState(Items) = traySendWait, 'Send waits for it');
  Check(TraySendNote(Items) = 'Sending once the upload finishes', TraySendNote(Items));
  Check(TraySummary(Items) = '3 attachments: a.txt, clip.png, c.txt (uploading 1)',
    TraySummary(Items));
  TrayUploadDone(Items[1], True, 'uploads/s1/clip.png', '');
  Check((Items[1].State = atReady) and (Items[1].Path = 'uploads/s1/clip.png'),
    'an upload''s answer lands on its item');
  Check(TraySendState(Items) = traySendNow, 'then Send goes');
  Check(TraySendNote(Items) = '', 'and says nothing');
  Check(TraySub(Items[1]) = '2.0 KB' + DOT + 'PNG image', 'a ready chip: ' + TraySub(Items[1]));
  Check(Pos('Saved as uploads/s1/clip.png', TrayHint(Items[1])) > 0, 'its hint says where');
  Msg := TrayCompose(Items, 'look');
  Check(Msg =
    'Attached file: a.txt' + #10 + '```' + #10 + 'A' + #10 + '```' + #10 + #10 +
    'Attached file: uploads/s1/clip.png (image/png, 2.0 KB) -- saved in the workspace at that path' +
    #10 + #10 +
    'Attached file: c.txt' + #10 + '```' + #10 + 'C' + #10 + '```' + #10 + #10 + 'look',
    'the message the web writes: ' + Msg);
  Check(TrayCompose([], 'just text') = 'just text', 'no items: what was typed');
  TrayUploadDone(Items[2], False, '', 'unauthorized');
  Check((Items[2].State = atError) and (Items[2].Err = 'Upload failed: unauthorized'),
    'a failed upload says why');
  Check(TraySendState(Items) = traySendRefuse, 'Send refuses while one failed');
  Check(Pos('remove it', TraySendNote(Items)) > 0, TraySendNote(Items));
  Check(Pos('Attached file: c.txt', TrayCompose(Items, '')) = 0,
    'a failed item is never in the message');
  SetLength(Items, 5);
  for I := 3 to 4 do
    Items[I] := TrayFromText(I + 1, 'f' + IntToStr(I) + '.txt', 'x');
  Check(TraySummary(Items) = '5 attachments: a.txt, clip.png, c.txt, +2 more',
    TraySummary(Items));

  { the upload's address }
  Check(TrayUploadSession('') = 'chat', 'a new chat uploads into uploads/chat');
  Check(TrayUploadSession('s-1') = 's-1', 'a chat into its own folder');
  Check(TrayUploadPath('desktop-a b', 'r' + #$C3#$A9 + 'sum' + #$C3#$A9 + ' 1.pdf') =
    '/v1/uploads?session=desktop-a%20b&name=r%C3%A9sum%C3%A9%201.pdf',
    'percent-encoded UTF-8: ' + TrayUploadPath('desktop-a b', 'r' + #$C3#$A9 + 'sum' + #$C3#$A9 + ' 1.pdf'));
end;

procedure TestPending;
var
  P: TTrayPending;
begin
  WriteLn('a Send waiting for uploads, and the chat it was pressed in');
  P := TrayPendingNone;
  Check(TrayPendingNext(P, 'A', 1, traySendNow) = trayPendingHold, 'nothing armed: nothing goes');
  P := TrayPendingArm('A', 1);
  Check(TrayPendingNext(P, 'A', 1, traySendWait) = trayPendingHold, 'still uploading: waits');
  Check(TrayPendingNext(P, 'A', 1, traySendNow) = trayPendingSend, 'all in, same chat: sends');
  Check(TrayPendingNext(P, 'A', 1, traySendRefuse) = trayPendingRefused, 'one failed: refused');
  Check(TrayPendingNext(P, 'B', 2, traySendNow) = trayPendingMoved, 'another chat opened: not sent');
  Check(TrayPendingNext(P, 'A', 3, traySendNow) = trayPendingMoved,
    'left and opened again: not sent (the web compares the turns too)');
  Check(TrayPendingNext(P, 'B', 1, traySendNow) = trayPendingMoved, 'another id, same generation: not sent');
  P := TrayPendingArm('', 4);
  Check(TrayPendingNext(P, 'C', 4, traySendNow) = trayPendingSend,
    'a new chat that got its id meanwhile is the same chat');
  Check(TrayPendingNext(P, '', 5, traySendNow) = trayPendingMoved, 'New chat pressed: not sent');
  Check(Pos('Press Send to send it here', TRAY_MOVED_NOTE) > 0, 'the web''s notice');
end;

procedure TestProjects;
var
  Field, Count: Integer;
  Slug, Err, From, Body, Got: string;
  Rows: TStudioProjects;
  Users: TArray<string>;
  O, R: TJsonObject;
  A: TJsonArray;
begin
  Check(NewAppCheck('', 'x', Field) = 'Give it a name.', 'a name first');
  Check(Field = 1, 'the name field');
  Check(NewAppCheck('  ', 'x', Field) <> '', 'spaces are no name');
  Check(NewAppCheck('Packing list', ' ', Field) =
    'Say what it should do -- that is the agent''s first message.', 'then the idea');
  Check(Field = 2, 'the idea field');
  Check(NewAppCheck('Packing list', 'A checklist', Field) = '', 'both: it goes');
  Body := NewAppBody(' Packing list ', ' A checklist ');
  O := TJsonObject.Parse(Body);
  try
    Check(O.GetStr('title') = 'Packing list', 'the title, trimmed');
    Check(O.GetStr('description') = 'A checklist', 'the idea as its description');
  finally
    O.Free;
  end;
  O := TJsonObject.Parse(NewAppBody(Repeated('n', 100), 'x'));
  try
    Check(Length(O.GetStr('title')) = NewAppNameMax, 'a name at most 80 long');
  finally
    O.Free;
  end;

  Check(NewAppCreated(201, '{"name":"packing-list","title":"Packing list"}', Slug, Err) and
    (Slug = 'packing-list') and (Err = ''), 'made: its slug');
  Check(not NewAppCreated(409, '{"error":"a project named packing-list exists"}', Slug, Err) and
    (Err = 'a project named packing-list exists') and (Slug = ''), 'refused: the gateway''s words');
  Check(not NewAppCreated(500, '', Slug, Err) and
    (Err = 'The project could not be made (http 500).'), 'no words: the status');
  Check(not NewAppCreated(200, '{"ok":true}', Slug, Err), 'an answer with no name is no project');
  Check(not NewAppCreated(500, '{"name":"half-made"}', Slug, Err) and (Err <> ''),
    'a failed answer that names a project is still a failure');

  Check(ParseProjects('{"projects":[{"name":"a","title":"Alpha","description":"does a",' +
    '"has_app":true,"app_kind":"html"},{"name":"b","has_app":false},{"title":"no name"},' +
    '{"name":"c","has_app":true}]}', Rows), 'the list reads');
  Check(Length(Rows) = 3, 'a row per named project');
  Check((ProjectRowTitle(Rows[0]) = 'Alpha') and (ProjectRowSub(Rows[0]) = 'does a') and
    (ProjectRowKind(Rows[0]) = 'html'), 'a row with everything');
  Check((ProjectRowTitle(Rows[1]) = 'b') and (ProjectRowSub(Rows[1]) = 'b') and
    (ProjectRowKind(Rows[1]) = 'no app'), 'a row with only a name');
  Check(ProjectRowKind(Rows[2]) = 'app', 'an app of no kind');
  Check(ParseProjects('{"projects":[]}', Rows) and (Length(Rows) = 0), 'an empty list');
  Check(not ParseProjects('<html>', Rows), 'not a list');
  Check(not ParseProjects('{"x":1}', Rows), 'no projects key');

  Check(ProjectSessionId('packing-list') = 'desktop-packing-list', 'the conversation id');
  Check(ProjectOfSession('desktop-packing-list') = 'packing-list', 'and back');
  Check(ProjectOfSession('desktop-shell') = '', 'the shell is not a project');
  Check(ProjectOfSession('s-1') = '', 'a plain chat is not one');
  Check(ProjectOfSession('desktop-Bad_Name') = '', 'nor a name that is no slug');

  Check(SessionUserTexts('{"messages":[{"role":"user","content":"q1"},' +
    '{"role":"assistant","content":"a1"},{"role":"tool","content":"t"},' +
    '{"role":"user","content":"q2"}]}', Users) and (Length(Users) = 2) and
    (Users[0] = 'q1') and (Users[1] = 'q2'), 'a stored session''s questions');
  Check(SessionUserTexts('{"messages":[]}', Users) and (Length(Users) = 0), 'none yet');
  Check(SessionUserTexts('{"id":"x"}', Users) and (Length(Users) = 0), 'an empty session');
  Check(not SessionUserTexts('', Users), 'nothing to read');

  { the rewind rule (rcRewindFor) }
  Check(not ProjectRewindFor(['q1', 'q2'], ['q1', 'q2'], From, Count), 'a new question replaces nothing');
  Check(not ProjectRewindFor([], [], From, Count), 'a first question replaces nothing');
  Check(ProjectRewindFor(['q1'], ['q1', 'q2'], From, Count) and (From = 'q2') and (Count = 1),
    'Retry of the last: one dropped, from q2');
  Check(ProjectRewindFor([], ['q1'], From, Count) and (From = 'q1') and (Count = 1),
    'Retry of the only one');
  Check(ProjectRewindFor(['q1'], ['q1', 'q2', 'q3'], From, Count) and (From = 'q2') and (Count = 2),
    'Edit of an earlier one: two dropped');
  Check(not ProjectRewindFor(['x', 'y'], ['q1', 'q2'], From, Count), 'the two disagree: nothing cut');
  Check(not ProjectRewindFor(['old', 'q1', 'q2'], ['q1', 'q2'], From, Count),
    'compacted at the front: compared from the end');

  { the project turn's body }
  Body := '{"stream":true,"mode":"build","messages":[{"role":"system","content":"S"},' +
    '{"role":"user","content":"q1"},{"role":"assistant","content":"a1"},' +
    '{"role":"user","content":"q2"}]}';
  Check(ProjectTurnBody(Body, 's-1', [], [], False) = Body, 'a plain chat''s body is left alone');
  Got := ProjectTurnBody(Body, 'desktop-pack', ['q1'], ['q1'], True);
  O := TJsonObject.Parse(Got);
  try
    A := O.ChildArray('messages');
    try
      Check((A <> nil) and (A.Count = 2), 'only the system and the new message: ' + Got);
      if (A <> nil) and (A.Count = 2) then
      begin
        R := A.ItemObject(0);
        Check(R.GetStr('role') = 'system', 'the system first');
        R.Free;
        R := A.ItemObject(1);
        Check((R.GetStr('role') = 'user') and (R.GetStr('content') = 'q2'), 'then the new one');
        R.Free;
      end;
    finally
      A.Free;
    end;
    Check(O.GetBool('session_context'), 'the gateway holds the rest');
    Check(O.GetStr('session_title') = 'Desktop: pack', 'filed as the desktop files it');
    Check(Pos('PasClaw project "pack"', O.GetStr('system')) > 0, 'the project named');
    Check(Pos('action="app", name="pack"', O.GetStr('system')) > 0, 'and how to build it');
    Check(O.GetStr('mode') = 'build', 'the rest of the body kept');
    Check(not O.Has('session_rewind'), 'a new question rewinds nothing');
  finally
    O.Free;
  end;
  Got := ProjectTurnBody(Body, 'desktop-pack', ['q1'], ['q1', 'q2'], True);
  O := TJsonObject.Parse(Got);
  try
    R := O.ChildObject('session_rewind');
    Check((R <> nil) and (R.GetStr('from') = 'q2') and (R.GetInt('count') = 1),
      'a Retry says what it replaces: ' + Got);
    R.Free;
  finally
    O.Free;
  end;
  Got := ProjectTurnBody(Body, 'desktop-pack', ['q1'], ['q1', 'q2'], False);
  Check(Pos('session_rewind', Got) = 0, 'not when the stored copy is unknown');
  Got := ProjectTurnBody('{"messages":[{"role":"user","content":"q"},' +
    '{"role":"assistant","content":"a"}]}', 'desktop-pack', [], [], False);
  O := TJsonObject.Parse(Got);
  try
    A := O.ChildArray('messages');
    Check((A <> nil) and (A.Count = 0), 'a last message that is not the user''s is not sent');
    A.Free;
  finally
    O.Free;
  end;
end;

{ ---- end to end ---- }

(* A plain request, as Studio's own HttpText makes one: the status and the
   body, a refusal's included. *)
function HttpCall(const Method, Url, Token, Body: string; out Status: Integer): string;
var
  H: TIdHTTP;
  Req: TStringStream;
begin
  Result := '';
  Status := 0;
  H := TIdHTTP.Create(nil);
  Req := nil;
  try
    H.HTTPOptions := H.HTTPOptions + [hoNoProtocolErrorException, hoWantProtocolErrorContent];
    if Token <> '' then
      H.Request.CustomHeaders.Values['Authorization'] := 'Bearer ' + Token;
    H.Request.ContentType := 'application/json';
    try
      if Method = 'POST' then
      begin
        Req := TStringStream.Create(Body);
        Result := H.Post(Url, Req);
      end
      else
        Result := H.Get(Url);
      Status := H.ResponseCode;
    except
      on E: Exception do
        Result := E.Message;
    end;
  finally
    Req.Free;
    H.Free;
  end;
end;

type
  TProbe = class
    Progress: Integer;
    Calls: Integer;
    Done: Boolean;
    DoneId: Integer;
    Ok: Boolean;
    Path, Err: string;
    procedure OnProgress(Id, Percent: Integer);
    procedure OnDone(Id: Integer; AOk: Boolean; const APath, AErr: string);
  end;

procedure TProbe.OnProgress(Id, Percent: Integer);
begin
  Inc(Calls);
  Progress := Percent;
end;

procedure TProbe.OnDone(Id: Integer; AOk: Boolean; const APath, AErr: string);
begin
  Done := True;
  DoneId := Id;
  Ok := AOk;
  Path := APath;
  Err := AErr;
end;

function WaitDone(P: TProbe; Ms: Integer): Boolean;
var
  T: Integer;
begin
  T := 0;
  while (not P.Done) and (T < Ms) do
  begin
    CheckSynchronize(20);
    Inc(T, 20);
  end;
  Result := P.Done;
end;

procedure Pump(Ms: Integer);
var
  T: Integer;
begin
  T := 0;
  while T < Ms do
  begin
    CheckSynchronize(20);
    Inc(T, 20);
  end;
end;

procedure TestEndToEnd(const Base, Token: string);
var
  U: TTrayUploader;
  P: TProbe;
  F, D, Body, Slug, Slug2, Err, Name: string;
  Status: Integer;
  B: TBytes;
  I: Integer;
  C: TPasClawClient;
  Raw: TBytes;
  Total: Int64;
  Rows: TStudioProjects;
  Users: TArray<string>;
  Found: Boolean;
begin
  D := TempDir;
  F := D + PathDelim + 'shot.png';
  SetLength(B, 400000);
  for I := 0 to High(B) do
    B[I] := (I * 13) mod 256;
  WriteBytes(F, B);

  U := TTrayUploader.Create;
  P := TProbe.Create;
  try
    U.OnProgress := P.OnProgress;
    U.OnDone := P.OnDone;

    { with the token: lands, with progress heard on this thread }
    U.Start(1, Base, Token, TrayUploadSession('studio-e2e'), 'shot.png', F, False);
    Check(U.IsRunning(1) and (U.Running = 1), 'the upload runs');
    Check(WaitDone(P, 30000), 'the upload ends');
    Check(P.Ok and (P.DoneId = 1), 'with the token it lands: ' + P.Err);
    Check(P.Path = 'uploads/studio-e2e/shot.png', 'in the chat''s folder: ' + P.Path);
    Check(P.Calls > 0, 'progress was heard');
    Check(U.Running = 0, 'and is no longer running');
    C := TPasClawClient.Create(Base);
    try
      C.Token := Token;
      Check(C.PeekFile(P.Path, 399990, 10, Raw, Total), 'the upload reads back');
      Check((Total = 400000) and (Length(Raw) = 10) and (Raw[9] = B[399999]),
        'byte for byte: ' + IntToStr(Total));
    finally
      C.Free;
    end;

    { without it: refused, with the gateway's reason }
    P.Done := False;
    U.Start(2, Base, '', 'studio-e2e', 'shot.png', F, False);
    Check(WaitDone(P, 30000), 'the tokenless upload ends');
    Check(not P.Ok, 'without the token it is refused');
    Check(P.Err <> '', 'saying why: ' + P.Err);

    { a name with letters past ASCII }
    P.Done := False;
    Name := 'r' + #$C3#$A9 + 'sum' + #$C3#$A9 + '.png';
    U.Start(3, Base, Token, 'studio-e2e', Name, F, False);
    Check(WaitDone(P, 30000) and P.Ok, 'a non-ASCII name lands: ' + P.Err);
    Check(P.Path = 'uploads/studio-e2e/r_sum.png',
      'under that name, its accents made plain and its extension kept: ' + P.Path);

    { a temporary copy (a pasted image) is gone once it went up }
    P.Done := False;
    WriteBytes(D + PathDelim + 'tmp-paste.png', B);
    U.Start(4, Base, Token, 'studio-e2e', 'pasted-1.png', D + PathDelim + 'tmp-paste.png', True);
    Check(WaitDone(P, 30000) and P.Ok, 'a pasted image lands');
    Check(not FileExists(D + PathDelim + 'tmp-paste.png'), 'and its temp file is removed');

    { cancelled: no answer }
    P.Done := False;
    U.Start(5, Base, Token, 'studio-e2e', 'stop.png', F, False);
    U.KeepOnly([1, 2]);
    Check(not U.IsRunning(5), 'a removed chip''s upload is cancelled');
    Pump(1500);
    Check(not P.Done, 'and reports nothing');
  finally
    U.Free;
    P.Free;
  end;
  DeleteFile(F);

  { New app's body makes a project the list then has; its conversation is
    empty before the first turn }
  Body := HttpCall('POST', Base + '/v1/projects', Token,
    NewAppBody('Studio e2e app', 'A list of things'), Status);
  Check(NewAppCreated(Status, Body, Slug, Err), 'New app made a project: ' + Body + ' ' + Err);
  Check(Slug <> '', 'with a slug');
  Body := HttpCall('POST', Base + '/v1/projects', '', NewAppBody('x', 'y'), Status);
  Check((Status = 401) and not NewAppCreated(Status, Body, Slug2, Err) and (Err <> ''),
    'without the token New app is refused, with a reason: ' + Err);
  Body := HttpCall('GET', Base + '/v1/projects', Token, '', Status);
  Check(ParseProjects(Body, Rows), 'the list reads: ' + Body);
  Found := False;
  for I := 0 to High(Rows) do
    if (Rows[I].Name = Slug) and (ProjectRowTitle(Rows[I]) = 'Studio e2e app') and
      (ProjectRowSub(Rows[I]) = 'A list of things') then
      Found := True;
  Check(Found, 'and shows it, titled, with its idea');
  Body := HttpCall('GET', Base + '/v1/sessions/' + ProjectSessionId(Slug) + '?if_absent=empty',
    Token, '', Status);
  Check((Status = 200) and SessionUserTexts(Body, Users) and (Length(Users) = 0),
    'its conversation reads as empty before its first turn: ' + IntToStr(Status) + ' ' + Body);
end;

var
  Base, Token: string;
begin
  TestTray;
  TestPending;
  TestProjects;
  Base := GetEnvironmentVariable('STUDIO_FILES_GW');
  Token := GetEnvironmentVariable('STUDIO_FILES_TOKEN');
  if Base <> '' then
    TestEndToEnd(Base, Token)
  else
    WriteLn('  skip: end to end needs STUDIO_FILES_GW (make test-studio-chat-files sets it)');
  WriteLn(Format('studio_chat_files_tests: %d checks, %d failed', [Checks, Fails]));
  if Fails > 0 then
    Halt(1);
end.
