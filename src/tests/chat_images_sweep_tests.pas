program chat_images_sweep_tests;
(*
  The maintenance pass's cleanup of saved chat pictures
  (PasClaw.Session.ChatImages, step 2c of PasClaw.Maintain):

    - a picture a saved conversation names is kept, however old it and
      the conversation are: named by the live <id>.json, or only by the
      <id>.log.jsonl transcript or the <id>.orig.json copy (a turn that
      compaction or pruning took out of the live file), by a subagent's
      conversation, by a session in another workspace;
    - a picture nothing names goes once older than the grace period, and
      not before;
    - nothing but img-<64 hex>.<png|jpg|gif|webp> files directly in
      <home>/chat-images is touched: other names, a directory, a link;
    - a dry run removes nothing;
    - a conversation file that does not parse (damaged, half-written) or
      cannot be read, or no sessions directory at all: nothing is removed
      that run, and the report says why;
    - RunMaintenance runs it and reports the count and bytes;
    - maintenance.chat_images_days round-trips through config.json.

  Run with PASCLAW_HOME pointing at a scratch directory.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads, BaseUnix,{$ENDIF}
  SysUtils, Classes, DateUtils,
  PasClaw.Utils,
  PasClaw.Config,
  PasClaw.Crypto.HMAC,
  PasClaw.Session.ChatImages,
  PasClaw.Maintain;

var
  Failures: Integer = 0;
  Passes: Integer = 0;
  BaseHome, Home, ImgDir, Sess1, Sess2: string;
  NowU: Int64;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then Inc(Passes)
  else
  begin
    Inc(Failures);
    WriteLn('FAIL: ' + Msg);
  end;
end;

procedure WriteF(const Path, Text: string);
var
  L: TStringList;
begin
  ForceDirectories(ExtractFilePath(Path));
  L := TStringList.Create;
  try
    L.Text := Text;
    L.SaveToFile(Path);
  finally
    L.Free;
  end;
end;

procedure SetAgeDays(const Path: string; Days: Double);
begin
  FileSetDate(Path, DateTimeToFileDate(UnixToDateTime(NowU, False) - Days));
end;

{ A picture file for Tag, Days old; returns its hash. }
function Img(const Tag: string; Days: Double; const Ext: string = '.png'): string;
var
  P: string;
begin
  Result := BytesToHexLower(SHA256Bytes(StringToBytes(Tag)));
  P := JoinPath(ImgDir, 'img-' + Result + Ext);
  WriteF(P, 'picture ' + Tag);
  SetAgeDays(P, Days);
end;

function ImgPath(const Hash: string; const Ext: string = '.png'): string;
begin
  Result := JoinPath(ImgDir, 'img-' + Hash + Ext);
end;

{ A session file naming Hashes the way MessageToJSON writes them. }
function SessionJSON(const Hashes: array of string): string;
var
  i: Integer;
  Imgs: string;
begin
  Imgs := '';
  for i := 0 to High(Hashes) do
  begin
    if Imgs <> '' then Imgs := Imgs + ',';
    Imgs := Imgs + '{"mime":"image/png","path":"' +
            StringReplace(ImgPath(Hashes[i]), '\', '\\', [rfReplaceAll]) + '"}';
  end;
  Result := '{"meta":{"id":"x"},"messages":[{"role":"user","content":"see","images":[' +
            Imgs + ']}]}';
end;

var
  CaseNo: Integer = 0;

{ Every case gets a home of its own under the scratch directory, so no
  case sees another's files and nothing has to be deleted between them. }
procedure ResetHome;
begin
  Inc(CaseNo);
  Home := JoinPath(BaseHome, Format('case-%d', [CaseNo]));
  ImgDir := JoinPath(Home, ChatImagesDirName);
  Sess1 := JoinPath(JoinPath(Home, 'workspace'), 'sessions');
  Sess2 := JoinPath(JoinPath(Home, 'workspace2'), 'sessions');
  ForceDirectories(ImgDir);
  ForceDirectories(Sess1);
end;

function Sweep(DryRun: Boolean = False): TChatImageSweep;
begin
  Result := SweepChatImages(Home, ChatImageSessionDirs(Home), 1, NowU, DryRun);
end;

procedure TestKeepAndRemove;
var
  Live, LogOnly, OrigOnly, SubOnly, Ancient, OtherWs, Gone, Fresh: string;
  R: TChatImageSweep;
begin
  ResetHome;
  Live     := Img('live', 10);
  LogOnly  := Img('log-only', 40);
  OrigOnly := Img('orig-only', 40);
  SubOnly  := Img('subagent-only', 40);
  Ancient  := Img('ancient', 400);
  OtherWs  := Img('other-workspace', 40);
  Gone     := Img('nobody', 3);
  Fresh    := Img('in-flight', 1 / 24);

  WriteF(JoinPath(Sess1, 'chat-a.json'), SessionJSON([Live]));
  { compacted: the live file no longer has the turn, its log and copy do }
  WriteF(JoinPath(Sess1, 'chat-b.json'), SessionJSON([]));
  WriteF(JoinPath(Sess1, 'chat-b.log.jsonl'),
         '{"role":"user","content":"hi"}' + sLineBreak +
         '{"role":"user","content":"look","images":[{"mime":"image/png","path":"' +
         ImgPath(LogOnly) + '"}]}' + sLineBreak);
  WriteF(JoinPath(Sess1, 'chat-b.orig.json'), SessionJSON([OrigOnly]));
  { a subagent's conversation, in a subdirectory and a .sub file }
  WriteF(JoinPath(JoinPath(Sess1, 'subagents'), 'bg-1.json'), SessionJSON([SubOnly]));
  { months-old conversation, months-old picture }
  WriteF(JoinPath(Sess1, 'chat-old.json'), SessionJSON([Ancient]));
  SetAgeDays(JoinPath(Sess1, 'chat-old.json'), 400);
  { another workspace }
  WriteF(JoinPath(Sess2, 'chat-w2.json'), SessionJSON([OtherWs]));

  R := Sweep;
  Check(not R.Aborted, 'the sweep runs: ' + R.Reason);
  Check(FileExists(ImgPath(Live)), 'named by a live session: kept');
  Check(FileExists(ImgPath(LogOnly)), 'named only by a compacted session''s .log.jsonl: kept');
  Check(FileExists(ImgPath(OrigOnly)), 'named only by an .orig.json copy: kept');
  Check(FileExists(ImgPath(SubOnly)), 'named only by a subagent conversation: kept');
  Check(FileExists(ImgPath(Ancient)), 'named by a 400-day-old session, 400 days old: kept');
  Check(FileExists(ImgPath(OtherWs)), 'named by a session in another workspace: kept');
  Check(not FileExists(ImgPath(Gone)), 'named by nothing, 3 days old: removed');
  Check(FileExists(ImgPath(Fresh)), 'named by nothing, an hour old: kept (grace period)');
  Check(R.Candidates = 8, Format('8 candidates (got %d)', [R.Candidates]));
  Check(R.Referenced = 6, Format('6 referenced (got %d)', [R.Referenced]));
  Check(R.TooNew = 1, 'one too new');
  Check(R.Removed = 1, 'one removed');
  Check(R.BytesRemoved = Length('picture nobody' + sLineBreak), Format('its bytes counted (%d)', [R.BytesRemoved]));
  Check(R.FilesRead = 7, Format('every conversation file read (got %d)', [R.FilesRead]));

  { a longer grace keeps it }
  Gone := Img('nobody-2', 3);
  R := SweepChatImages(Home, ChatImageSessionDirs(Home), 5, NowU, False);
  Check(FileExists(ImgPath(Gone)) and (R.TooNew = 2), 'within chat_images_days=5: kept');
end;

procedure TestForeignAndLinks;
var
  Hash, Outside: string;
  R: TChatImageSweep;
begin
  ResetHome;
  Hash := BytesToHexLower(SHA256Bytes(StringToBytes('foreign')));
  WriteF(JoinPath(ImgDir, 'notes.txt'), 'mine');
  SetAgeDays(JoinPath(ImgDir, 'notes.txt'), 30);
  WriteF(JoinPath(ImgDir, 'img-' + UpperCase(Hash) + '.png'), 'upper');
  SetAgeDays(JoinPath(ImgDir, 'img-' + UpperCase(Hash) + '.png'), 30);
  WriteF(JoinPath(ImgDir, 'img-' + Hash + '.bmp'), 'bmp');
  SetAgeDays(JoinPath(ImgDir, 'img-' + Hash + '.bmp'), 30);
  WriteF(JoinPath(ImgDir, 'img-' + Hash + '.png.tmp'), 'tmp');
  SetAgeDays(JoinPath(ImgDir, 'img-' + Hash + '.png.tmp'), 30);
  ForceDirectories(JoinPath(ImgDir, 'img-' + Hash + '.jpg'));
  WriteF(JoinPath(JoinPath(ImgDir, 'img-' + Hash + '.jpg'), 'inner.txt'), 'inner');
  WriteF(JoinPath(ImgDir, 'img-' + Copy(Hash, 1, 63) + '.png'), 'short');
  SetAgeDays(JoinPath(ImgDir, 'img-' + Copy(Hash, 1, 63) + '.png'), 30);
  WriteF(JoinPath(Sess1, 'chat.json'), SessionJSON([]));
  {$IFDEF UNIX}
  Outside := JoinPath(JoinPath(Home, 'outside'), 'precious.png');
  WriteF(Outside, 'precious');
  SetAgeDays(Outside, 30);
  fpSymlink(PChar(Outside), PChar(ImgPath(Hash, '.gif')));
  {$ENDIF}
  R := Sweep;
  Check(R.Candidates = 0, Format('no candidates among foreign names (got %d)', [R.Candidates]));
  Check(FileExists(JoinPath(ImgDir, 'notes.txt')), 'notes.txt untouched');
  Check(FileExists(JoinPath(ImgDir, 'img-' + UpperCase(Hash) + '.png')), 'upper-case hex untouched');
  Check(FileExists(JoinPath(ImgDir, 'img-' + Hash + '.bmp')), '.bmp untouched');
  Check(FileExists(JoinPath(ImgDir, 'img-' + Hash + '.png.tmp')), '.tmp untouched');
  Check(FileExists(JoinPath(JoinPath(ImgDir, 'img-' + Hash + '.jpg'), 'inner.txt')),
        'a directory with an image name, and what is in it, untouched');
  Check(FileExists(JoinPath(ImgDir, 'img-' + Copy(Hash, 1, 63) + '.png')), 'a short hash untouched');
  {$IFDEF UNIX}
  Check(FileExists(Outside), 'a link''s target untouched');
  Check(fpReadLink(ImgPath(Hash, '.gif')) <> '', 'the link itself is left');
  {$ENDIF}
  Check(IsChatImageName('img-' + Hash + '.webp') and IsChatImageName('img-' + Hash + '.jpg') and
        not IsChatImageName('img-' + Hash + '.jpeg') and not IsChatImageName('xmg-' + Hash + '.png'),
        'IsChatImageName');
end;

procedure TestDryRun;
var
  Gone: string;
  R: TChatImageSweep;
begin
  ResetHome;
  Gone := Img('nobody', 3);
  WriteF(JoinPath(Sess1, 'chat.json'), SessionJSON([]));
  R := Sweep(True);
  Check((R.Removed = 1) and FileExists(ImgPath(Gone)), 'a dry run counts and removes nothing');
end;

procedure TestAbort;
var
  Gone: string;
  R: TChatImageSweep;
begin
  { damaged JSON }
  ResetHome;
  Gone := Img('nobody', 3);
  WriteF(JoinPath(Sess1, 'chat.json'), SessionJSON([]));
  WriteF(JoinPath(Sess1, 'damaged.json'), '{"meta":{"id":"x"},"messages":[{"role":"us');
  R := Sweep;
  Check(R.Aborted and FileExists(ImgPath(Gone)), 'a session that does not parse: nothing removed');
  Check(Pos('damaged.json', R.Reason) > 0, 'and the reason names it: ' + R.Reason);

  { a half-written transcript line }
  ResetHome;
  Gone := Img('nobody', 3);
  WriteF(JoinPath(Sess1, 'chat.json'), SessionJSON([]));
  WriteF(JoinPath(Sess1, 'chat.log.jsonl'), '{"role":"user","content":"a"}' + sLineBreak +
                                            '{"role":"user","content":"b","ima');
  R := Sweep;
  Check(R.Aborted and FileExists(ImgPath(Gone)), 'a half-written .log.jsonl: nothing removed');

  { a damaged file in another workspace stops it too }
  ResetHome;
  Gone := Img('nobody', 3);
  WriteF(JoinPath(Sess1, 'chat.json'), SessionJSON([]));
  WriteF(JoinPath(Sess2, 'bad.json'), 'not json at all');
  R := Sweep;
  Check(R.Aborted and FileExists(ImgPath(Gone)), 'a damaged file in workspace2: nothing removed');

  { unreadable (root reads everything, so only as another user) }
  {$IFDEF UNIX}
  if fpGetEUid <> 0 then
  begin
    ResetHome;
    Gone := Img('nobody', 3);
    WriteF(JoinPath(Sess1, 'chat.json'), SessionJSON([]));
    WriteF(JoinPath(Sess1, 'locked.json'), SessionJSON([]));
    fpChmod(JoinPath(Sess1, 'locked.json'), 0);
    R := Sweep;
    Check(R.Aborted and FileExists(ImgPath(Gone)), 'an unreadable session: nothing removed');
    fpChmod(JoinPath(Sess1, 'locked.json'), &644);
  end
  else
    WriteLn('chat_images_sweep_tests: (running as root: the unreadable-file case is skipped)');
  {$ENDIF}

  { no sessions directory at all }
  ResetHome;
  RemoveDir(Sess1);   { empty: made by ResetHome }
  Gone := Img('nobody', 3);
  R := Sweep;
  Check(R.Aborted and FileExists(ImgPath(Gone)), 'no sessions directory: nothing removed');
  Check(Pos('no sessions directory', R.Reason) > 0, 'and says so');

  { no pictures: nothing to do, nothing read }
  ResetHome;
  R := Sweep;
  Check(not R.Aborted and (R.Candidates = 0) and (R.FilesRead = 0), 'no pictures: no work');
end;

procedure TestMaintenance;
var
  O: TMaintainOptions;
  R: TMaintainReport;
  Err, Text, Gone, Kept: string;
begin
  ResetHome;
  Gone := Img('nobody', 3);
  Kept := Img('somebody', 300);
  WriteF(JoinPath(Sess1, 'chat.json'), SessionJSON([Kept]));
  O := DefaultMaintainOptions(nil);
  O.Home := Home;
  O.Workspace := 'workspace';
  O.NowUnix := NowU;
  Check(O.ChatImagesDays = 1, 'the default grace is 1 day');
  Check(RunMaintenance(O, R, Err), 'maintenance runs: ' + Err);
  Check(not FileExists(ImgPath(Gone)) and FileExists(ImgPath(Kept)),
        'maintenance removes the unreferenced picture and keeps the named one');
  Check(R.ChatImages.Removed = 1, 'the report counts it');
  Text := RenderMaintenanceReport(O, R);
  Check(Pos('saved chat pictures no conversation names, older than 1 day (maintenance.chat_images_days): 1 removed', Text) > 0,
        'the report says so: ' + Text);

  Gone := Img('nobody-again', 3);
  WriteF(JoinPath(Sess1, 'broken.json'), '{');
  Check(RunMaintenance(O, R, Err), 'maintenance runs');
  Check(FileExists(ImgPath(Gone)), 'with a damaged session, maintenance removes nothing');
  Check(Pos('saved chat pictures: none removed', RenderMaintenanceReport(O, R)) > 0,
        'and the report says why');
end;

procedure TestConfig;
var
  C: TConfig;
  J: string;
begin
  C := TConfig.Create;
  try
    Check(C.Maintenance.ChatImagesDays = 1, 'config default 1');
    Check(Pos('chat_images_days', C.ToJSON) = 0, 'the default is not written');
    C.Maintenance.ChatImagesDays := 7;
    J := C.ToJSON;
  finally
    C.Free;
  end;
  C := TConfig.Create;
  try
    C.FromJSON(J);
    Check(C.Maintenance.ChatImagesDays = 7, 'maintenance.chat_images_days round-trips');
    C.FromJSON('{"maintenance":{"chat_images_days":0}}');
    Check(C.Maintenance.ChatImagesDays = 1, 'below 1 is 1');
  finally
    C.Free;
  end;
end;

begin
  BaseHome := GetEnvironmentVariable('PASCLAW_HOME');
  if BaseHome = '' then
  begin
    WriteLn('chat_images_sweep_tests: set PASCLAW_HOME to a scratch directory');
    Halt(2);
  end;
  BaseHome := JoinPath(ExcludeTrailingPathDelimiter(ExpandFileName(BaseHome)),
                       FormatDateTime('yyyymmddhhnnsszzz', Now));
  NowU := DateTimeToUnix(Now, False);
  TestKeepAndRemove;
  TestForeignAndLinks;
  TestDryRun;
  TestAbort;
  TestMaintenance;
  TestConfig;
  if Failures > 0 then
  begin
    WriteLn(Format('chat_images_sweep_tests: %d FAILED, %d passed', [Failures, Passes]));
    Halt(1);
  end;
  WriteLn(Format('chat_images_sweep_tests: OK (%d checks)', [Passes]));
end.
