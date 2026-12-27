program studio_text_tests;
(*
  Studio's FMX-free text helpers (studio/PasclawText.pas), the ones the
  Memory tab is built on:

    - the note list: newest first; same time by name, numbers as numbers;
      the total; finding the open note again; "1 note" / "3 notes"; a
      search hit's path to the note's name, either slash;
    - a fact's details line, with only what the fact has;
    - a search snippet on one line, cut with an ellipsis;
    - a note as readable text: headings, bullets and boxes, numbers,
      quotes, rules, code kept as written, a table's rule line gone, the
      inline markers out (not inside code), links with their address,
      and what must be left alone: 2 * 3, snake_case, a lone star;
    - the KB tab: a document's path inside its source, its folder, the
      uploads folder shown short, documents by path, a hit found among the
      documents, a score as a share of the best;
    - the Files tab: the gateway's separator, joining, the parent, the
      breadcrumb inside a root and outside, how much of it fits, folders
      first, the count line, line numbers;
    - the Skills tab: kinds, sources, versions, integrity and staged
      actions in words; a row's details line and facts, with and without
      an install record; the filter; catalog targets; whether a catalog
      hit is installed already;
    - the Cron tab: a schedule in words (the web UI's cases and more),
      the field count, what a job runs and where it posts;
    - the Checkpoints tab: the common folder, paths inside it, Added /
      Changed / Edited, the restored note, the gateway's timestamps, the
      short age;
    - the Stats tab: a share as a percentage, the reset note;
    - the Relay tab: names joined with "and", the provider line in its
      three states, a worker's models, ages, the online / stale line;
    - the Logs tab: SSE lines across chunk boundaries, JSON unescaping,
      the level prefix, the filter, a reconnect's replay, the printed line,
      the count;
    - the MCP tab: states, the card line and facts, the notes, the summary,
      tools to their server, env lines and their problems, names, commands,
      what a save did, catalog entries;
    - the Vault tab: web URLs and their short form, a result's title, line
      and count, an entry's tags, warning and text, Build With's context;
    - the Workflow tab: tool names, sorting, the summary, rows saved and
      waiting, steps, the state, the leave question, a refused save;
    - the Settings tab: sections, what a search shows, parent paths, where
      the selection goes, model paths, counts, the state line;
    - the Background tab: durations, states, rows, facts, the summary,
      transcript lines, follow-up replies;
    - chat's Context panel: token counts, shares, the glance, the total,
      a part's line, the note;
    - chat's App pane: a chat's project, apps origins, the page address,
      the notes, the run question;
    - chat's tool cards: a part for reading (JSON as lines, an MCP result
      unwrapped, a script as a labelled block, plain text, errors, limits)
      and which of its URLs are pictures;
    - the thinking level beside the chat's model box: the value, the names,
      the level in force, the button's label and hint, /think's step, and
      whether the button shows its name, its sign, or is left out.

  Studio builds only with Delphi; this unit is the part FPC can check.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils,
  PasclawText;

var Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok   ', Msg)
  else begin WriteLn('  FAIL ', Msg); Inc(Failures); end;
end;

procedure CheckEq(const Got, Want, Msg: string);
begin
  Check(Got = Want, Msg);
  if Got <> Want then
  begin
    WriteLn('       want: ', StringReplace(Want, sLineBreak, '\n', [rfReplaceAll]));
    WriteLn('       got:  ', StringReplace(Got, sLineBreak, '\n', [rfReplaceAll]));
  end;
end;

const
  BULLET  = #$E2#$80#$A2;
  RULE    = #$E2#$94#$80;
  DRULE   = #$E2#$95#$90;
  BAR     = #$E2#$94#$82;
  BOX     = #$E2#$98#$90;
  BOXDONE = #$E2#$98#$91;
  DOT     = #$C2#$B7;
  ELLIPSIS = #$E2#$80#$A6;

function Note(const Name: string; Size, Mtime: Int64): TMemoryNote;
begin
  Result.Name := Name;
  Result.Size := Size;
  Result.Mtime := Mtime;
end;

function L(const Parts: array of string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(Parts) do
  begin
    if i > 0 then Result := Result + sLineBreak;
    Result := Result + Parts[i];
  end;
end;

function R(N: Integer; const G: string): string;
var
  i: Integer;
begin
  Result := '';
  for i := 1 to N do Result := Result + G;
end;

(* What Studio says when "Send to background" comes to nothing: a plain
   sentence for each reason the gateway gives, never its jargon. *)
procedure TestBgSendRefusal;
begin
  Check(BgSendRefusalText('nothing_waiting', 'x', 'command') =
        'That command has already finished.', 'a command that is gone');
  Check(BgSendRefusalText('finished', 'x', 'subagent') =
        'That subagent has already finished.', 'a subagent that finished');
  Check(Pos('as soon as it has started', BgSendRefusalText('starting', '', 'subagent')) > 0, 'still starting');
  Check(BgSendRefusalText('background', ' It is already in the background (bg-1). ', 'subagent') =
        'It is already in the background (bg-1).', 'already there: the gateway''s sentence');
  Check(BgSendRefusalText('other', '', 'command') <> '', 'nothing said: still a sentence');
  Check(BG_SEND_HINT = BG_SEND_CAPTION + ' ' + BG_SEND_DASH +
        ' the chat carries on and the result comes back when it is done', 'the tooltip');
end;

procedure TestNotes;
var
  N: TMemoryNotes;
  Names: string;
  i: Integer;
begin
  WriteLn('the note list');
  SetLength(N, 6);
  N[0] := Note('MEMORY.md',        900, 1000);
  N[1] := Note('2026-12-01.md',    100, 3000);
  N[2] := Note('note-10.md',        50, 2000);
  N[3] := Note('Note-2.md',         70, 2000);
  N[4] := Note('2026-12-02.md',    300, 5000);
  N[5] := Note('undated.md',        10, 0);
  SortNotesNewestFirst(N);
  Names := '';
  for i := 0 to High(N) do Names := Names + N[i].Name + ' ';
  CheckEq(Names, '2026-12-02.md 2026-12-01.md Note-2.md note-10.md MEMORY.md undated.md ',
    'newest first; the same second by name, 2 before 10, case ignored; no time last');
  Check(NotesTotalSize(N) = 1430, 'the total is the sum of the sizes');
  Check(FindNote(N, 'memory.md') = 4, 'the open note is found again by name, case ignored');
  Check(FindNote(N, 'gone.md') = -1, 'a note no longer listed is not found');
  SetLength(N, 0);
  SortNotesNewestFirst(N);
  Check(NotesTotalSize(N) = 0, 'no notes: nothing to sort, a total of 0');

  Check(NaturalCompareText('a2', 'a10') < 0, 'a2 < a10');
  Check(NaturalCompareText('a010', 'a10') = 0, 'leading zeros do not count');
  Check(NaturalCompareText('ABC', 'abc') = 0, 'case is ignored');
  Check(NaturalCompareText('abc', 'abcd') < 0, 'a prefix sorts first');
  Check(NaturalCompareText('b', 'a10') > 0, 'letters still order letters');

  CheckEq(CountNoun(1, 'note', 'notes'), '1 note', 'one note');
  CheckEq(CountNoun(0, 'note', 'notes'), '0 notes', 'no notes');
  CheckEq(CountNoun(12, 'match', 'matches'), '12 matches', 'twelve matches');

  CheckEq(NoteBaseName('workspace/memory/2026-12-01.md'), '2026-12-01.md', 'a / path');
  CheckEq(NoteBaseName('C:\pc\workspace\memory\MEMORY.md'), 'MEMORY.md', 'a \ path');
  CheckEq(NoteBaseName('USER.md'), 'USER.md', 'a bare name');
end;

procedure TestFacts;
begin
  WriteLn('fact details');
  CheckEq(MemoryFactMeta('static', 'global', '12', '2026-11-30', '2027-01-01'),
    'static ' + DOT + ' global ' + DOT + ' #12 ' + DOT + ' event 2026-11-30 ' + DOT +
    ' until 2027-01-01', 'everything a fact can have');
  CheckEq(MemoryFactMeta('dynamic', '', '3', '', ''),
    'dynamic ' + DOT + ' #3', 'only what the fact has');
  CheckEq(MemoryFactMeta('', '', '', '', ''), '', 'nothing: an empty line');
end;

procedure TestSnippet;
begin
  WriteLn('search snippets');
  CheckEq(OneLineSnippet('  the  staging'#10'server '#13#10' is «kestrel»  ', 0),
    'the staging server is «kestrel»', 'whitespace and line breaks become single spaces');
  CheckEq(OneLineSnippet('abcdef ghij', 7), 'abcdef' + ELLIPSIS, 'cut at the limit, with an ellipsis');
  CheckEq(OneLineSnippet('short', 40), 'short', 'short enough: unchanged');
end;

function Doc(const Path, Root: string): TKbDoc;
begin
  Result.Path := Path;
  Result.Root := Root;
  Result.Rel := KbRelPath(Path, Root);
  Result.Chunks := 1;
  Result.Mtime := 0;
end;

procedure TestKb;
var
  D: TKbDocs;
  Rels: string;
  i: Integer;
begin
  WriteLn('the KB tab');
  CheckEq(KbRelPath('/docs/guides/install.md', '/docs'), 'guides/install.md',
    'a path inside its source');
  CheckEq(KbRelPath('/docs/guides/install.md', '/docs/'), 'guides/install.md',
    'a source with a trailing slash');
  CheckEq(KbRelPath('C:\kb\a\b.txt', 'C:\kb'), 'a\b.txt', 'backslashes');
  CheckEq(KbRelPath('/docs2/x.md', '/docs'), 'x.md',
    'a prefix that stops mid-name is not the source: the base name');
  CheckEq(KbRelPath('/elsewhere/x.md', ''), 'x.md', 'no source: the base name');
  CheckEq(KbDirOf('/docs/guides/install.md'), '/docs/guides', 'the folder');
  CheckEq(KbDirOf('C:\kb\a.txt'), 'C:\kb', 'the folder, backslashes');
  CheckEq(KbDirOf('a.txt'), '', 'a bare name has no folder');
  CheckEq(KbRootLabel('/home/u/.pasclaw/workspace/kb-files'), 'workspace/kb-files',
    'the uploads folder, short');
  CheckEq(KbRootLabel('C:\Users\u\.pasclaw\work\kb-files\'), 'work/kb-files',
    'the uploads folder of another workspace, backslashes, trailing slash');
  CheckEq(KbRootLabel('/srv/docs'), '/srv/docs', 'any other source as it is');
  Check(KbIsUploads('/x/workspace/kb-files') and not KbIsUploads('/x/kb-files-old'),
    'only kb-files itself is the uploads folder');

  SetLength(D, 4);
  D[0] := Doc('/docs/ch10.md', '/docs');
  D[1] := Doc('/docs/Ch2.md', '/docs');
  D[2] := Doc('/w/kb-files/notes.txt', '/w/kb-files');
  D[3] := Doc('/docs/a/z.md', '/docs');
  SortKbDocsByPath(D);
  Rels := '';
  for i := 0 to High(D) do Rels := Rels + D[i].Rel + ' ';
  CheckEq(Rels, 'a/z.md Ch2.md ch10.md notes.txt ', 'documents by path, 2 before 10, case ignored');
  Check(FindKbDoc(D, '/docs/ch10.md') = 2, 'a hit is found among the documents by its path');
  Check(FindKbDoc(D, '/docs/missing.md') = -1, 'a hit beyond the first 500 is not');

  Check(ScoreShare(-6.5, 13.0) = 50, 'a BM25 score: half the best');
  Check(ScoreShare(0.032, 0.032) = 100, 'the best hit is 100');
  Check(ScoreShare(1, 0) = 0, 'no best: 0, not a division by zero');
  Check(ScoreShare(-20, 13) = 100, 'never above 100');
end;

function Crumbs(const C: TFsCrumbs): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(C) do
  begin
    if i > 0 then Result := Result + ' | ';
    Result := Result + C[i].Caption + '=' + C[i].Path;
  end;
end;

function Ints(const A: TIntArray): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(A) do
  begin
    if i > 0 then Result := Result + ',';
    Result := Result + IntToStr(A[i]);
  end;
end;

function Entry(const Name: string; IsDir: Boolean): TFsEntry;
begin
  Result.Name := Name;
  Result.IsDir := IsDir;
  Result.Size := 0;
  Result.Mtime := 0;
end;

procedure TestFiles;
var
  E: TFsEntries;
  Names: string;
  i: Integer;
begin
  WriteLn('the Files tab');
  Check(FsSep('/home/u') = '/', 'a slash path: /');
  Check(FsSep('C:\Users\u') = '\', 'a Windows path: \');
  Check(FsSep('C:/Users/u') = '/', 'a Windows path written with slashes: /');
  CheckEq(FsJoin('/home/u', 'a.txt'), '/home/u/a.txt', 'join, slash');
  CheckEq(FsJoin('C:\Users\u', 'a.txt'), 'C:\Users\u\a.txt',
    'join in the gateway''s separator, whatever Studio runs on');
  CheckEq(FsJoin('/', 'etc'), '/etc', 'join under the root');
  CheckEq(FsNorm('/home/u/'), '/home/u', 'trailing separators go');
  CheckEq(FsNorm('/'), '/', 'the root stays');
  CheckEq(FsNorm('C:\'), 'C:\', 'a drive root stays');

  CheckEq(Crumbs(FsSegments('/home/u/src')),
    '/=/ | home=/home | u=/home/u | src=/home/u/src', 'segments of a slash path');
  CheckEq(Crumbs(FsSegments('C:\Users\u')),
    'C:=C:\ | Users=C:\Users | u=C:\Users\u', 'segments of a Windows path');
  CheckEq(Crumbs(FsSegments('/home//u/')), '/=/ | home=/home | u=/home/u',
    'doubled and trailing separators');
  CheckEq(FsParent('/home/u'), '/home', 'the parent');
  CheckEq(FsParent('/home'), '/', 'the parent of a top folder is the root');
  CheckEq(FsParent('/'), '', 'the root has none');
  CheckEq(FsParent('C:\Users'), 'C:\', 'a drive''s top folder: the drive');
  CheckEq(FsLastName('/home/u/src/'), 'src', 'the last step');
  CheckEq(FsLastName('/'), '', 'the root has no name');

  CheckEq(Crumbs(FsCrumbs('/p/ws/src/pkg', '/p/ws', '/q')),
    'Workspace=/p/ws | src=/p/ws/src | pkg=/p/ws/src/pkg',
    'inside the workspace: from its name');
  CheckEq(Crumbs(FsCrumbs('/p/ws', '/p/ws/', '')), 'Workspace=/p/ws/',
    'the workspace itself');
  CheckEq(Crumbs(FsCrumbs('/q/x', '/p/ws', '/q')), 'Launch dir=/q | x=/q/x',
    'inside the launch folder');
  CheckEq(Crumbs(FsCrumbs('/p/wsx/a', '/p/ws', '')), '/=/ | p=/p | wsx=/p/wsx | a=/p/wsx/a',
    'a folder whose name only starts like the workspace is outside it');
  CheckEq(Crumbs(FsCrumbs('C:\w\a', 'C:\w', '')), 'Workspace=C:\w | a=C:\w\a',
    'inside a Windows workspace');

  CheckEq(Ints(FitCrumbs([40, 30, 30], 200, 20)), '0,1,2', 'all fit');
  CheckEq(Ints(FitCrumbs([40, 30, 30], 0, 20)), '0,1,2', 'width unknown: all');
  CheckEq(Ints(FitCrumbs([40, 50, 50, 30, 30], 150, 20)), '0,-1,3,4',
    'too wide: the first, an ellipsis, the tail that fits');
  CheckEq(Ints(FitCrumbs([80, 50, 90], 100, 20)), '-1,2',
    'very narrow: an ellipsis and the current folder');
  CheckEq(Ints(FitCrumbs([40, 50, 30], 100, 20)), '0,-1,2', 'the middle goes first');

  SetLength(E, 5);
  E[0] := Entry('zeta.txt', False);
  E[1] := Entry('src', True);
  E[2] := Entry('file10.txt', False);
  E[3] := Entry('Docs', True);
  E[4] := Entry('file2.txt', False);
  SortFsEntries(E);
  Names := '';
  for i := 0 to High(E) do Names := Names + E[i].Name + ' ';
  CheckEq(Names, 'Docs src file2.txt file10.txt zeta.txt ',
    'folders first, then files; by name, 2 before 10, case ignored');
  CheckEq(FsCountText(3, 12), '3 folders, 12 files', 'folders and files');
  CheckEq(FsCountText(1, 0), '1 folder', 'one folder');
  CheckEq(FsCountText(0, 1), '1 file', 'one file');
  CheckEq(FsCountText(0, 0), '', 'an empty folder: nothing');

  CheckEq(NumberLines('a'#10'b'#10), L(['1  a', '2  b']), 'numbered; a final line break is not a line');
  CheckEq(NumberLines('x'#13#10#13#10'y'), L(['1  x', '2  ', '3  y']), 'CRLF; an empty line keeps its number');
  CheckEq(Copy(NumberLines('1'#10'2'#10'3'#10'4'#10'5'#10'6'#10'7'#10'8'#10'9'#10'10'), 1, 4), ' 1  ',
    'numbers right-aligned to the widest');
  CheckEq(NumberLines(''), '', 'an empty file: nothing');
end;

function Skill(const Id, Name, Kind, Desc: string): TSkillInfo;
begin
  Result.Id := Id;
  Result.Name := Name;
  Result.Kind := Kind;
  Result.Description := Desc;
  Result.Path := '';
  Result.Integrity := '';
  Result.HasProvenance := False;
  Result.Source := '';
  Result.Slug := '';
  Result.Version := '';
  Result.InstalledAt := '';
  Result.Sha256 := '';
end;

procedure TestSkills;
var
  S, P: TSkillInfo;
  All: TSkillInfos;
begin
  WriteLn('the Skills tab');
  CheckEq(SkillKindLabel(''), 'Knowledge', 'no kind: Knowledge');
  CheckEq(SkillKindLabel('PROMPT'), 'Prompt', 'a kind, case ignored');
  CheckEq(SkillKindLabel('wasm'), 'wasm', 'an unknown kind as given');
  Check(SkillKindTip('shell') <> '', 'a known kind has a sentence');
  CheckEq(SkillKindTip('wasm'), '', 'an unknown one has none');
  CheckEq(SkillSourceLabel('pasclawhub'), 'pasclaw.dev', 'the hub''s two names');
  CheckEq(SkillSourceLabel('hub'), 'pasclaw.dev', 'the hub''s two names, again');
  CheckEq(SkillSourceLabel('gitea'), 'gitea', 'an unknown source as given');
  CheckEq(SkillVersionLabel('1.2'), 'v1.2', 'a version gets its v');
  CheckEq(SkillVersionLabel('v2'), 'v2', 'once');
  CheckEq(SkillVersionLabel(''), '', 'no version: nothing');
  CheckEq(SkillIntegrityLabel('modified'), 'Changed since install', 'integrity in words');
  CheckEq(SkillIntegrityLabel(''), '', 'no record: nothing to say');
  Check(SkillIntegrityOk('') and SkillIntegrityOk('OK') and not SkillIntegrityOk('incomplete'),
    'only a change is a warning');
  CheckEq(SkillActionLabel('patch'), 'Edit', 'a staged patch is an edit');
  CheckEq(SkillActionLabel('create'), 'New skill', 'a staged create is a new skill');

  S := Skill('pdf', 'PDF tools', 'shell', 'Fill and merge PDFs.');
  CheckEq(SkillMeta(S), 'Shell', 'no record: just the kind');
  CheckEq(SkillFacts(S), L(['Kind: Shell. A shell command the agent can call as a tool.',
    'Source: Not recorded. ClawHub installs keep a record of where a skill came from; others do not.']),
    'facts without a record');

  P := Skill('weather', 'Weather', '', '');
  P.Path := '/w/skills/weather/SKILL.md';
  P.HasProvenance := True;
  P.Source := 'clawhub';
  P.Slug := 'weather';
  P.Version := '1.4.0';
  P.InstalledAt := '2026-11-30T10:00:00Z';
  P.Sha256 := 'abc123';
  P.Integrity := 'ok';
  CheckEq(SkillMeta(P), 'Knowledge' + META_SEP + 'ClawHub v1.4.0',
    'with a record: the source and version; an unchanged skill says nothing more');
  P.Integrity := 'modified';
  CheckEq(SkillMeta(P), 'Knowledge' + META_SEP + 'ClawHub v1.4.0' + META_SEP +
    'Changed since install', 'a changed skill says so on its row');
  CheckEq(SkillFacts(P), L([
    'Kind: Knowledge. Instructions the agent reads when the task comes up. Adds no tool.',
    'File: /w/skills/weather/SKILL.md',
    'Source: ClawHub' + META_SEP + 'weather' + META_SEP + 'v1.4.0',
    'Installed: 2026-11-30T10:00:00Z',
    'Archive SHA-256: abc123',
    'Files: A file''s contents changed after it was installed.']), 'facts with a record');

  Check(SkillMatches(S, '  pdf ') and SkillMatches(S, 'MERGE') and SkillMatches(S, ''),
    'the filter: name, description, case ignored, empty matches');
  Check(not SkillMatches(S, 'weather'), 'the filter leaves out the rest');
  CheckEq(CatalogTarget('clawhub', 'x'), 'clawhub:x', 'a ClawHub hit installs as clawhub:');
  CheckEq(CatalogTarget('pasclawhub', 'x'), 'hub:x', 'a pasclaw.dev hit as hub:');
  SetLength(All, 2);
  All[0] := S;
  All[1] := P;
  All[1].Id := 'weather-local';
  Check(SkillInstalled(All, 'pdf'), 'installed: by id');
  Check(SkillInstalled(All, 'weather'), 'installed: by the slug its record names');
  Check(not SkillInstalled(All, 'maps'), 'not installed');
end;

procedure TestCron;
begin
  WriteLn('the Cron tab');
  { The web UI's own cases (webui_cron_e2e.js), word for word. }
  CheckEq(CronReading('0 9 * * 1-5'), 'Weekdays at 09:00', 'weekdays');
  CheckEq(CronReading('*/5 * * * *'), 'Every 5 minutes', 'every 5 minutes');
  CheckEq(CronReading('0 17 * * 5'), 'Every Friday at 17:00', 'one day of the week');
  CheckEq(CronReading('* * * * *'), 'Every minute', 'every minute');
  CheckEq(CronReading('0 * * * *'), 'Every hour, on the hour', 'every hour');
  CheckEq(CronReading('30 */6 * * *'), 'Every 6 hours at :30', 'every 6 hours');
  CheckEq(CronReading('*/7 * * * *'), '', 'a step that does not divide the hour: no words');
  CheckEq(CronReading('0 9 * * 0,6'), 'Weekends at 09:00', 'weekends');
  CheckEq(CronReading('0 9 1 * *'), 'Monthly on day 1 at 09:00', 'monthly');
  CheckEq(CronReading('0 9 * 1 *'), '', 'a month: no words');
  CheckEq(CronReading('0 9 * * 1,3,5'), 'Mon, Wed and Fri at 09:00', 'a list of days');
  CheckEq(CronReading('bad'), '', 'not an expression');
  { And more. }
  CheckEq(CronReading('  15   *  * * *  '), 'Every hour at :15', 'extra spaces');
  CheckEq(CronReading('*/1 * * * *'), 'Every minute', 'a step of one');
  CheckEq(CronReading('0 */1 * * *'), 'Every hour, on the hour', 'an hourly step of one');
  CheckEq(CronReading('5 4 * * *'), 'Every day at 04:05', 'every day, padded');
  CheckEq(CronReading('0 9 * * 7'), 'Every Sunday at 09:00', '7 is Sunday');
  CheckEq(CronReading('0 9 * * 0,7'), 'Every Sunday at 09:00', '0 and 7 are one day');
  CheckEq(CronReading('0 9 * * 0,1,2,3,4,5,6'), 'Every day at 09:00', 'all seven days');
  CheckEq(CronReading('0 9 * * 1,'), '', 'a trailing comma: no words');
  CheckEq(CronReading('0 9 * * mon'), '', 'day names: no words');
  CheckEq(CronReading('60 9 * * *'), '', 'minute 60: no words');
  CheckEq(CronReading('0 24 * * *'), '', 'hour 24: no words');
  CheckEq(CronReading('0 9 32 * *'), '', 'day 32: no words');
  CheckEq(CronReading('0 9 1 * 1'), '', 'a day of the month and of the week: no words');
  CheckEq(CronReading('0 9 * * 1 extra'), '', 'six fields: no words');
  Check((CronFieldCount('0 9 * * 1-5') = 5) and (CronFieldCount(' 0  9 ') = 2) and
    (CronFieldCount('') = 0), 'the field count');

  CheckEq(CronRunsText('daily-brief', 'slack'), 'Runs skill daily-brief, posts the result to Slack',
    'a skill that posts');
  CheckEq(CronRunsText('@Maintain', ''), 'Runs the nightly maintenance pass (@maintain)',
    'the maintenance pass');
  CheckEq(CronRunsText('x', 'webhook'), 'Runs skill x, posts the result to a webhook', 'a webhook');
  CheckEq(CronRunsText('x', 'matrix'), 'Runs skill x, posts the result to matrix',
    'an unknown channel as given');
end;

procedure TestCheckpoints;
var
  D: TDateTime;
begin
  WriteLn('the Checkpoints tab');
  CheckEq(CommonDir(['/w/src/a.pas', '/w/src/app/b.pas', '/w/README.md']), '/w',
    'the folder every file is under');
  CheckEq(CommonDir(['C:\w\src\a.pas', 'C:\w\src\b.pas']), 'C:/w/src',
    'Windows paths, as slashes');
  CheckEq(CommonDir(['/w/src/a.pas']), '/w/src', 'one file: its folder');
  CheckEq(CommonDir(['/a/x', '/b/y']), '', 'only the root in common: none');
  CheckEq(CommonDir(['/w/srcx/a', '/w/src/b']), '/w', 'a shared prefix that stops mid-name is not a folder');
  CheckEq(CommonDir(['/w/src/b', '/w/srcx/a']), '/w', 'the same, the other way round');
  CheckEq(CommonDir(['a/x', 'a/y']), '', 'a one-letter folder is not worth naming (as the web UI)');
  CheckEq(CommonDir([]), '', 'no files: none');
  CheckEq(RelUnder('/w/src/app/b.pas', '/w'), 'src/app/b.pas', 'a path inside the folder');
  CheckEq(RelUnder('C:\w\src\a.pas', 'C:/w'), 'src/a.pas', 'a Windows path inside it');
  CheckEq(RelUnder('/elsewhere/c.pas', '/w'), '/elsewhere/c.pas', 'outside it: whole');
  CheckEq(RelUnder('/wx/c.pas', '/w'), '/wx/c.pas', 'a name that only starts like it: whole');

  CheckEq(CheckpointFileKind('zpaq', True), 'Added', 'a created file');
  CheckEq(CheckpointFileKind('zpaq', False), 'Changed', 'an edited file');
  CheckEq(CheckpointFileKind('legacy', True), 'Edited', 'the legacy backend does not know');

  CheckEq(RestoredNote('Undone', [], '/w'), 'Undone. No files needed restoring.', 'nothing restored');
  CheckEq(RestoredNote('Undone', ['/w/a.pas'], '/w'), 'Undone. Restored 1 file: a.pas.', 'one file');
  CheckEq(RestoredNote('Redone', ['/w/a.pas', '/w/b.pas', '/w/c.pas'], '/w'),
    'Redone. Restored 3 files: a.pas, b.pas and c.pas.', 'three files');
  CheckEq(RestoredNote('Restored', ['/w/1', '/w/2', '/w/3', '/w/4', '/w/5', '/w/6', '/w/7', '/w/8'], '/w'),
    'Restored. Restored 8 files: 1, 2, 3, 4, 5, 6 and 2 more.', 'six names, then a count');

  Check(ParseLocalStamp('2026-12-02T06:10:30', D) and
    (FormatDateTime('yyyy-mm-dd hh:nn:ss', D) = '2026-12-02 06:10:30'), 'the gateway''s timestamp');
  Check(ParseLocalStamp('2026-12-02 06:10', D) and
    (FormatDateTime('hh:nn:ss', D) = '06:10:00'), 'a space, no seconds');
  Check(not ParseLocalStamp('2026-13-02T06:10:00', D), 'month 13 is not a date');
  Check(not ParseLocalStamp('yesterday', D) and not ParseLocalStamp('', D), 'not a timestamp');

  CheckEq(ShortAge(30), 'just now', 'seconds');
  CheckEq(ShortAge(-30), 'just now', 'a few seconds ahead');
  CheckEq(ShortAge(-3600), '', 'an hour ahead: no age');
  CheckEq(ShortAge(5 * 60), '5m ago', 'minutes');
  CheckEq(ShortAge(3 * 3600 + 59), '3h ago', 'hours');
  CheckEq(ShortAge(2 * 86400), '2d ago', 'days');
end;

procedure TestStats;
begin
  WriteLn('the Stats tab');
  CheckEq(SharePercentText(37, 100), '37%', 'a share');
  CheckEq(SharePercentText(1, 300), '<1%', 'under half a percent: <1%');
  CheckEq(SharePercentText(2, 300), '1%', 'two thirds of a percent rounds to 1%');
  CheckEq(SharePercentText(5, 0), '0%', 'no total: 0%');
  CheckEq(SharePercentText(0, 100), '0%', 'nothing: 0%');
  CheckEq(SharePercentText(100, 100), '100%', 'all of it');
  CheckEq(StatsResetNote(0), 'Totals reset.', 'a reset');
  CheckEq(StatsResetNote(1), 'Totals reset, except 1 session that is in use right now. ' +
    'Reset again once it is idle.', 'one session kept its counters');
  CheckEq(StatsResetNote(3), 'Totals reset, except 3 sessions that are in use right now. ' +
    'Reset again once they are idle.', 'three did');
end;

procedure TestRelay;
var
  State: string;
begin
  WriteLn('the Relay tab');
  CheckEq(JoinAnd([]), '', 'no names');
  CheckEq(JoinAnd(['a']), 'a', 'one name');
  CheckEq(JoinAnd(['a', 'b']), 'a and b', 'two names');
  CheckEq(JoinAnd(['a', 'b', 'c']), 'a, b and c', 'three names');

  CheckEq(RelayProviderText(['lan', 'gpu'], 'LAN', State),
    'Relay provider lan is configured and is the default, so chats run on ' +
    'these workers. Also configured: gpu.', 'the default is a relay (case ignored), another too');
  Check(State = 'ok', 'that is good news');
  CheckEq(RelayProviderText(['lan'], 'openai', State),
    'Relay provider lan is configured, but it isn''t the default (openai is), ' +
    'so only chats that choose it run here.', 'a relay that is not the default');
  Check(State = 'info', 'that is worth knowing');
  CheckEq(RelayProviderText(['a', 'b'], '', State),
    'Relay providers a and b are configured, but none is the default, so only ' +
    'chats that choose one of them run here.', 'two relays, no default named');
  CheckEq(RelayProviderText([], 'openai', State),
    'No relay provider is configured, so connected workers get no requests. ' +
    'Add a provider of kind relay in Settings.', 'no relay provider');
  Check(State = 'warn', 'that is a warning');

  CheckEq(RelayModelsText(['llama3', ' ', 'qwen2']), 'llama3, qwen2', 'models, blanks skipped');
  CheckEq(RelayModelsText([]), 'Any model', 'none named: any model');

  CheckEq(RelayAgeText(1200), 'just now', 'a second');
  CheckEq(RelayAgeText(-50), 'just now', 'a clock a little ahead');
  CheckEq(RelayAgeText(12400), '12s ago', 'seconds');
  CheckEq(RelayAgeText(5 * 60000), '5m ago', 'minutes');
  CheckEq(RelayAgeText(3 * 3600000), '3h ago', 'hours');
  CheckEq(RelayAgeText(50 * 3600000), '2d ago', 'days');
  Check(RELAY_STALE_MS = 30000, 'stale after 30 s, as in the web UI');

  CheckEq(RelayWorkersSummary(0, 0), 'No workers online', 'none');
  CheckEq(RelayWorkersSummary(1, 0), '1 worker online', 'one');
  CheckEq(RelayWorkersSummary(2, 1), '2 workers online' + META_SEP + '1 stale', 'two, one stale');
end;

function Txt(const Parts: array of string): TTextArray;
var
  i: Integer;
begin
  SetLength(Result, Length(Parts));
  for i := 0 to High(Parts) do
    Result[i] := Parts[i];
end;

function Joined(const A: TTextArray): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(A) do
  begin
    if i > 0 then Result := Result + '|';
    Result := Result + A[i];
  end;
end;

procedure TestLogs;
var
  Buf, Lv, Msg: string;
  Got: TTextArray;
begin
  WriteLn('the Logs tab');
  Buf := '';
  Got := SseTakeData(Buf, 'data: [info] one'#10#10'data: [warn] tw');
  CheckEq(Joined(Got), '[info] one', 'a complete event; the rest waits');
  Got := SseTakeData(Buf, 'o'#10#10'data: [error] three'#13#10#13#10);
  CheckEq(Joined(Got), '[warn] two|[error] three', 'a line finished by the next chunk; CRLF');
  CheckEq(Buf, '', 'nothing left over');
  Got := SseTakeData(Buf, ': keep-alive'#10#10'event: x'#10'data:[debug] tight'#10#10);
  CheckEq(Joined(Got), '[debug] tight', 'comments and other fields skipped; data: without a space');
  Got := SseTakeData(Buf, 'data: say \"hi\" at C:\\temp\n2\u00e9'#10);
  CheckEq(Joined(Got), 'say "hi" at C:\temp'#10'2' + #$C3#$A9, 'JSON escapes, \u as UTF-8');
  CheckEq(JsonUnescapeText('bad \u12 end'), 'bad \u12 end', 'a short \u is kept as written');

  ParseLogLine('[WARN] disk low', Lv, Msg);
  Check((Lv = 'warn') and (Msg = 'disk low'), 'a level, lower-cased, and the message');
  ParseLogLine('[info]tight', Lv, Msg);
  Check((Lv = 'info') and (Msg = 'tight'), 'no space after the bracket');
  ParseLogLine('plain line', Lv, Msg);
  Check((Lv = '') and (Msg = 'plain line'), 'no level');
  ParseLogLine('[not a level] x', Lv, Msg);
  Check((Lv = '') and (Msg = '[not a level] x'), 'a bracket that is not a level');

  Check(LogLineMatches('warn', 'Disk low', '', True, True, True, True), 'all on: shown');
  Check(not LogLineMatches('debug', 'x', '', True, True, True, False), 'debug off: hidden');
  Check(not LogLineMatches('warn', 'x', '', True, False, True, True), 'warn off: hidden');
  Check(LogLineMatches('trace', 'x', '', False, False, False, False), 'another level: shown');
  Check(LogLineMatches('warn', 'Disk low', 'DISK', True, True, True, True), 'the filter, case ignored');
  Check(LogLineMatches('warn', 'Disk low', 'warn', True, True, True, True), 'the filter sees the level');
  Check(not LogLineMatches('info', 'Disk low', 'cpu', True, True, True, True), 'the filter hides the rest');

  CheckEq(IntToStr(ReplayNewFrom(Txt([]), Txt(['a', 'b']))), '0', 'nothing shown yet: all of it is new');
  CheckEq(IntToStr(ReplayNewFrom(Txt(['a', 'b', 'c']), Txt(['a', 'b', 'c', 'd', 'e']))), '3',
    'the replay repeats what was shown, then the new lines');
  CheckEq(IntToStr(ReplayNewFrom(Txt(['x', 'b', 'c']), Txt(['b', 'c', 'd']))), '2',
    'the buffer has dropped the oldest shown lines');
  CheckEq(IntToStr(ReplayNewFrom(Txt(['ok', 'ok']), Txt(['ok', 'ok', 'new', 'ok', 'tick']))), '2',
    'a repeated line: the run that matches most of what was shown');
  CheckEq(IntToStr(ReplayNewFrom(Txt(['q', 'x']), Txt(['z', 'x', 'a', 'z', 'x', 'b']))), '5',
    'two runs as good as each other: the newer one');
  CheckEq(IntToStr(ReplayNewFrom(Txt(['z']), Txt(['a', 'b']))), '-1', 'no overlap: -1');

  CheckEq(FormatLogLine('warn', 'disk low', '14:05:09'), '14:05:09  WARN   disk low', 'a line with its time');
  CheckEq(FormatLogLine('', 'plain', ''), '          LOG    plain', 'from the buffer, no level');
  CheckEq(LogCountText(0, 0), '', 'no lines');
  CheckEq(LogCountText(120, 120), '120 lines', 'all shown');
  CheckEq(LogCountText(12, 120), '12 of 120 lines shown', 'filtered');
end;

function McpSrv(const Name, Cmd, Args, State, Apply: string;
  Enabled: Boolean): TMcpServer;
begin
  Result := Default(TMcpServer);
  Result.Name := Name;
  Result.Cmd := Cmd;
  Result.Args := Args;
  Result.Enabled := Enabled;
  Result.State := State;
  Result.Error := '';
  Result.ProtocolVersion := '';
  Result.Negotiation := '';
  Result.ServerName := '';
  Result.ServerVersion := '';
  Result.Apply := Apply;
  Result.Removed := False;
end;

procedure TestMcpDirectory;
var
  R: TMcpDirRow;
begin
  WriteLn('the MCP tab''s directory');
  CheckEq(McpDirectoryHeadText('hub', 17, '', 1000, 1000),
    'From the PasClaw directory (17)', 'the directory, fresh');
  CheckEq(McpDirectoryHeadText('cache', 17, 'http 0: connection refused', 1000, 1000 + 3 * 3600),
    'From the PasClaw directory (17, saved 3h ago; offline: http 0: connection refused)',
    'a kept list, its age and why');
  CheckEq(McpDirectoryHeadText('cache', 2, '', 0, 5000),
    'From the PasClaw directory (2, saved; offline)', 'a kept list of unknown age');
  CheckEq(McpDirectoryHeadText('built-in', 5, 'timeout', 0, 5000),
    'Built in (5); the directory is offline: timeout', 'the bundled servers, and why');
  CheckEq(McpDirectoryHeadText('hub', 0, '', 1, 1), 'The directory lists no servers',
    'an empty directory');
  R.Slug := 'pulado';
  R.Name := 'Pulado Arcade Studio';
  R.Summary := 'Build games'#10'from templates.';
  R.Transport := 'http';
  CheckEq(McpDirectoryRowText(R), 'Pulado Arcade Studio' + META_SEP + 'Build games from templates.',
    'a row: name and summary on one line');
  R.Transport := 'stdio';
  R.Name := '';
  R.Summary := '';
  CheckEq(McpDirectoryRowText(R), 'pulado' + META_SEP + 'stdio',
    'no name: the slug; a command server says so');
  CheckEq(McpDirectoryFailText('ws', 422, 'transport websocket not supported yet'),
    'PasClaw can''t connect to ws yet: transport websocket not supported yet', '422');
  CheckEq(McpDirectoryFailText('gone', 404, 'x'), 'gone is no longer in the directory', '404');
  CheckEq(McpDirectoryFailText('p', 502, 'the directory could not be read: timeout'),
    'Couldn''t read p from the directory: the directory could not be read: timeout', '502');
  CheckEq(McpDirectoryFailText('p', 0, ''), 'Couldn''t read p from the directory',
    'no answer at all');
  CheckEq(McpDirectoryFormNote('Pulado Arcade Studio', 'https://www.pulado.com/connect'),
    'Prefilled from the PasClaw directory: Pulado Arcade Studio. Docs: https://www.pulado.com/connect.',
    'the form note names it and its docs');
  CheckEq(McpDirectoryFormNote('X', ''), 'Prefilled from the PasClaw directory: X.',
    'no docs: no docs sentence');
  CheckEq(McpRefreshToolsText('pulado', 200, ''),
    'Refreshing pulado''s tools: it connects again and lists them afresh', 'refresh started');
  CheckEq(McpRefreshToolsText('pulado', 409, 'a chat is running and may be using its tools: refresh when it ends'),
    'Couldn''t refresh pulado''s tools: a chat is running and may be using its tools: refresh when it ends',
    'refresh refused, and why');
  CheckEq(McpRefreshToolsText('pulado', 500, ''), 'Couldn''t refresh pulado''s tools (HTTP 500)',
    'a bare failure');
end;

procedure TestMcp;
var
  S: TMcpServer;
  L: TMcpServers;
begin
  WriteLn('the MCP tab');
  Check(McpIsUrl(' HTTPS://x.dev/mcp'), 'a URL, any case, spaces around');
  Check(McpIsUrl('http://localhost:3000'), 'http too');
  Check(not McpIsUrl('npx'), 'a command');
  Check(not McpIsUrl('httpie'), 'not a URL just for starting with http');

  CheckEq(McpStateOf(McpSrv('a', 'npx', '', 'ready', '', False)), 'disabled', 'off in config.json: disabled, running or not');
  CheckEq(McpStateOf(McpSrv('a', 'npx', '', 'failed', '', True)), 'failed', 'failed');
  CheckEq(McpStateOf(McpSrv('a', 'npx', '', 'connecting', '', True)), 'connecting', 'connecting');
  CheckEq(McpStateOf(McpSrv('a', 'npx', '', '', '', True)), 'idle', 'never started: idle');
  CheckEq(McpStateOf(McpSrv('a', 'npx', '', 'weird', '', True)), 'idle', 'an unknown state: idle');
  CheckEq(McpStateLabel('idle'), 'Not connected', 'idle in words');
  CheckEq(McpStateLabel('disabled'), 'Disabled', 'disabled in words');

  CheckEq(McpCommandText('npx', '-y @x/y'), 'npx -y @x/y', 'a command and its args');
  CheckEq(McpCommandText('https://x.dev/mcp', 'Bearer ' + SECRET_MASK), 'https://x.dev/mcp', 'a URL''s header is not shown');
  CheckEq(McpCommandText(' uvx ', ''), 'uvx', 'no args');

  SetLength(L, 3);
  L[0] := McpSrv('git', 'npx', '', 'ready', '', True);
  L[1] := McpSrv('git__hub', 'npx', '', 'ready', '', True);
  L[2] := McpSrv('fs', 'npx', '', 'ready', '', True);
  CheckEq(McpToolServer('git__hub__search', L), 'git__hub', 'the longest name that starts it');
  CheckEq(McpToolServer('git__status', L), 'git', 'the shorter name when only it fits');
  CheckEq(McpToolServer('fs__', L), '', 'nothing after the "__": no server');
  CheckEq(McpToolServer('web_fetch', L), '', 'a built-in tool');
  CheckEq(McpToolShort('git__hub__search', 'git__hub'), 'search', 'the tool''s own name');
  CheckEq(McpToolShort('web_fetch', ''), 'web_fetch', 'no server: the whole name');
  CheckEq(McpToolDesc('[mcp:fs] Read a file', 'fs'), 'Read a file', 'the bridge''s tag dropped');
  CheckEq(McpToolDesc('[mcp:git] x', 'fs'), '[mcp:git] x', 'another server''s tag kept');

  S := McpSrv('fs', 'npx', '-y @m/fs /tmp', 'ready', '', True);
  CheckEq(McpServerLine(S, 12, True), 'stdio' + META_SEP + 'npx -y @m/fs /tmp' + META_SEP + '12 tools', 'a ready stdio server');
  CheckEq(McpServerLine(S, 0, True), 'stdio' + META_SEP + 'npx -y @m/fs /tmp' + META_SEP + '0 tools', 'ready with none: says 0');
  CheckEq(McpServerLine(S, 0, False), 'stdio' + META_SEP + 'npx -y @m/fs /tmp', 'tools unknown: left out');
  S := McpSrv('gh', 'https://api.x/mcp', 'Bearer ' + SECRET_MASK, '', '', True);
  CheckEq(McpServerLine(S, 0, True), 'HTTP' + META_SEP + 'https://api.x/mcp', 'a URL server not started: no count');
  S := McpSrv('gh', 'npx', '', 'failed', '', True);
  S.Error := 'spawn npx'#10'ENOENT';
  CheckEq(McpServerLine(S, 0, True), 'Couldn''t connect: spawn npx ENOENT', 'failed: why, on one line');
  S.Removed := True;
  S.State := 'ready';
  CheckEq(McpServerLine(S, 3, True), 'Removed from config.json' + META_SEP + '3 tools', 'removed but running');

  S := McpSrv('gh', 'npx', '', 'ready', '', True);
  CheckEq(McpServerFacts(S), '', 'nothing negotiated yet');
  S.ProtocolVersion := '2025-06-18';
  S.Negotiation := 'initialize';
  S.ServerName := 'github-mcp';
  S.ServerVersion := '1.2';
  CheckEq(McpServerFacts(S), 'Protocol 2025-06-18 via initialize' + META_SEP + 'Server github-mcp 1.2', 'protocol and server');
  S.ProtocolVersion := '';
  S.ServerName := '';
  CheckEq(McpServerFacts(S), 'Server 1.2', 'a version alone');

  CheckEq(McpServerNote(McpSrv('a', 'npx', '', 'ready', '', True), True), '', 'ready: nothing to say');
  CheckEq(McpServerNote(McpSrv('a', 'npx', '', 'ready', 'restart', True), True),
    'Changed in config.json. It runs as it was started until the gateway restarts.', 'changed while running');
  CheckEq(McpServerNote(McpSrv('a', 'npx', '', 'ready', 'restart', False), True),
    'Turned off in config.json. It keeps running until the gateway restarts.', 'turned off while running');
  CheckEq(McpServerNote(McpSrv('a', 'npx', '', '', '', False), True),
    'Turned off, so the gateway doesn''t start it.', 'off and not running');
  S := McpSrv('a', 'npx', '', 'failed', 'restart', True);
  S.Error := 'exit 1';
  CheckEq(McpServerNote(S, True), 'Changed in config.json. It runs as it was started until the ' +
    'gateway restarts. Couldn''t connect. exit 1', 'changed, and failed: both');
  Check(Pos('--no-mcp', McpServerNote(McpSrv('a', 'npx', '', '', 'restart', True), False)) > 0,
    'not connected, no live apply: names --no-mcp');
  Check(Pos('without going through the gateway', McpServerNote(McpSrv('a', 'npx', '', '', 'restart', True), True)) > 0,
    'not connected under live apply: added by hand');
  Check(Pos('Changed', McpServerNote(McpSrv('a', 'npx', '', '', 'restart', True), True)) = 0,
    'added since the gateway started: not running, so not "changed"');
  Check(Pos('Starting up', McpServerNote(McpSrv('a', 'npx', '', 'connecting', '', True), True)) = 1, 'connecting');
  S := McpSrv('old', '', '', 'ready', 'restart', True);
  S.Removed := True;
  CheckEq(McpServerNote(S, True), 'Removed from config.json. It keeps running until the gateway restarts.', 'removed');

  SetLength(L, 0);
  CheckEq(McpSummary(L, 0, True), 'No MCP servers configured', 'none');
  SetLength(L, 4);
  L[0] := McpSrv('a', 'npx', '', 'ready', '', True);
  L[1] := McpSrv('b', 'npx', '', 'ready', 'restart', True);
  L[2] := McpSrv('c', 'npx', '', 'failed', '', True);
  L[3] := McpSrv('d', 'npx', '', 'connecting', '', False);
  CheckEq(McpSummary(L, 24, True), '4 servers' + META_SEP + '2 ready' + META_SEP + '1 failed' + META_SEP +
    '24 tools' + META_SEP + '1 waiting for a restart', 'counts; a disabled one isn''t connecting');
  CheckEq(McpSummary(L, 0, False), '4 servers' + META_SEP + '2 ready' + META_SEP + '1 failed' + META_SEP +
    '1 waiting for a restart', 'tools unknown: left out');
  Check(not McpAnyConnecting(L), 'a disabled server connecting doesn''t count');
  L[3].Enabled := True;
  Check(McpAnyConnecting(L), 'an enabled one does');
  CheckEq(McpRestartNames(L), 'b', 'what waits for a restart');
  L[2].Apply := 'restart';
  CheckEq(McpRestartNames(L), 'b and c', 'two');

  { sign-in and live apply }
  S := McpSrv('notion', 'https://mcp.notion.com/mcp', '', 'failed', '', True);
  S.NeedsAuth := True;
  CheckEq(McpServerLine(S, 0, True), 'Needs a sign-in: open it and use Sign in', 'sign-in line');
  Check(Pos('use Sign in below', McpServerNote(S, True)) > 0, 'sign-in note');
  S.SignIn := 'pending';
  CheckEq(McpServerLine(S, 0, True), 'Waiting for the sign-in to finish', 'pending line');
  SetLength(L, 2);
  L[0] := S;
  L[1] := McpSrv('b', 'npx', '', 'ready', 'pending', True);
  Check(McpAnyConnecting(L), 'a sign-in waiting is looked at again');
  CheckEq(McpSummary(L, 3, True), '2 servers' + META_SEP + '1 ready' + META_SEP +
    '1 to sign in to' + META_SEP + '3 tools' + META_SEP + '1 not applied yet',
    'a sign-in is not a failure; pending counted');
  Check(Pos('applied when no chat is running', McpServerNote(L[1], True)) > 0, 'pending note');
  L[1].Removed := True;
  CheckEq(McpServerNote(L[1], True), 'Removed from config.json. It stops when no chat is running.', 'removed, pending');
  CheckEq(McpRestartNames(L), '', 'pending is not a restart');

  CheckEq(McpEnvToLines('A=1; B=2;;C=' + SECRET_MASK + ';'), 'A=1'#10'B=2'#10'C=' + SECRET_MASK, 'one a line, blanks out');
  CheckEq(McpEnvFromLines('A=1'#13#10#13#10' B=2 '#10'C=3;D=4'#13#10), 'A=1;B=2;C=3;D=4', 'lines back, CRLF and ";" both split');
  CheckEq(McpEnvFromLines(''), '', 'none');
  CheckEq(McpEnvFromLines('A=1'#13'B=2'), 'A=1;B=2', 'a lone CR separates too');
  CheckEq(McpEnvProblem('A=1'#10'B_2=x', ''), '', 'fine');
  CheckEq(McpEnvProblem('TOKEN', ''), 'Write each variable as NAME=value: "TOKEN" has no "=".', 'no =');
  CheckEq(McpEnvProblem('2X=1', ''), '"2X" isn''t a variable name: letters, digits and _, not starting with a digit.', 'a digit first');
  CheckEq(McpEnvProblem('A-B=1', ''), '"A-B" isn''t a variable name: letters, digits and _, not starting with a digit.', 'a dash');
  CheckEq(McpEnvProblem('A=1'#10'A=2', ''), '"A" is set twice.', 'twice');
  CheckEq(McpEnvProblem('TOKEN=' + SECRET_MASK, 'TOKEN=' + SECRET_MASK), '', 'a saved value kept under its name');
  CheckEq(McpEnvProblem('KEY=' + SECRET_MASK, 'TOKEN=' + SECRET_MASK),
    'Enter the value of "KEY" again: a renamed variable doesn''t keep its saved value.', 'a renamed saved value');
  CheckEq(McpEnvProblem('TOK=' + SECRET_MASK, 'TOKEN=' + SECRET_MASK),
    'Enter the value of "TOK" again: a renamed variable doesn''t keep its saved value.', 'a name that only starts the saved one');
  CheckEq(McpEnvProblem(SECRET_MASK, SECRET_MASK), '', 'the whole env masked: kept');
  CheckEq(McpEnvProblem('A=${HOME}', ''), '', 'a ${VAR} marker is a value');

  CheckEq(McpNameProblem('', []), 'Give the server a name.', 'no name');
  CheckEq(McpNameProblem('git-hub_2', ['fs']), '', 'a good name');
  CheckEq(McpNameProblem('_x', []), 'Use letters, digits, - and _ only, starting with a letter or digit. ' +
    'The name begins each of its tools'' names.', '_ first');
  CheckEq(McpNameProblem('a b', []), 'Use letters, digits, - and _ only, starting with a letter or digit. ' +
    'The name begins each of its tools'' names.', 'a space');
  CheckEq(McpNameProblem(StringOfChar('a', 48), []), '', '48 characters');
  CheckEq(McpNameProblem(StringOfChar('a', 49), []), 'Use 48 characters or fewer.', '49');
  CheckEq(McpNameProblem('GitHub', ['github']), 'Another server is already called "GitHub".', 'taken, case ignored');

  CheckEq(McpCmdProblem(' '), 'Enter the command that starts the server, or its URL.', 'nothing');
  CheckEq(McpCmdProblem('npx'), '', 'a command');
  CheckEq(McpCmdProblem('https://x.dev/mcp'), '', 'a URL');
  CheckEq(McpCmdProblem('https://'), 'Enter a full URL, such as https://example.com/mcp.', 'no host');
  CheckEq(McpCmdProblem('http:///mcp'), 'Enter a full URL, such as https://example.com/mcp.', 'an empty host');
  CheckEq(McpCmdProblem('https://x.dev/a b'), 'Enter a full URL, such as https://example.com/mcp.', 'a space');

  Check(McpHasMask('Bearer ' + SECRET_MASK), 'a mask');
  Check(not McpHasMask('Bearer abc'), 'no mask');

  CheckEq(McpApplyText('fs', [], []), '', 'nothing beyond config.json');
  CheckEq(McpApplyText('fs', ['fs'], []), ' Connecting fs now.', 'connected at once');
  CheckEq(McpApplyText('fs', [], ['fs']), ' Restart the gateway to apply it.', 'this one waits');
  CheckEq(McpApplyText('fs', ['fs'], ['git', 'db']), ' Connecting fs now. Restart the gateway to apply git and db.', 'others wait');

  CheckEq(McpCatalogEnv('stdio', 'GITHUB_TOKEN', ''), 'GITHUB_TOKEN=${GITHUB_TOKEN}', 'a command''s token variable');
  CheckEq(McpCatalogEnv('http', 'LINEAR_KEY', 'Bearer %s'), 'Authorization=Bearer ${LINEAR_KEY}', 'a URL''s header');
  CheckEq(McpCatalogEnv('http', 'X', ''), '', 'a URL with no header format');
  CheckEq(McpCatalogEnv('stdio', '', ''), '', 'no variable');
  CheckEq(McpCatalogEnv('stdio', 'BAD-NAME', ''), '', 'not a variable name');
  CheckEq(McpCatalogNote(True, 'notion', 'X'), 'Signs in with OAuth: once it is added, open it and use Sign in.', 'OAuth first');
  CheckEq(McpCatalogNote(False, 'gh', 'GITHUB_TOKEN'), 'Reads its token from $GITHUB_TOKEN on the gateway.', 'a token');
  CheckEq(McpCatalogNote(False, 'fs', ''), '', 'nothing needed');
end;

procedure TestVault;
var
  E: TVaultEntry;
  T: string;
begin
  WriteLn('the Vault tab');
  Check(Length(VAULT_SUGGESTIONS) = 5, 'five suggested searches, as the web UI');
  Check(VaultIsWeb('https://github.com/a/b'), 'https');
  Check(VaultIsWeb('HTTP://x.org'), 'http, any case');
  Check(not VaultIsWeb('https://'), 'no host');
  Check(not VaultIsWeb('javascript:alert(1)'), 'not the web');
  Check(not VaultIsWeb('https://x.org/a b'), 'a space');
  Check(not VaultIsWeb('git@github.com:a/b.git'), 'an ssh remote');

  CheckEq(VaultShortUrl('https://github.com/a/b.git'), 'github.com/a/b', 'scheme and .git off');
  CheckEq(VaultShortUrl('https://github.com/a/b.GIT/'), 'github.com/a/b.GIT', '.git only at the very end, then slashes');
  CheckEq(VaultShortUrl('https://gitlab.com/a/b//'), 'gitlab.com/a/b', 'trailing slashes');
  CheckEq(VaultShortUrl('https://x.org/p?ref=y#top'), 'x.org/p', 'query and fragment off');
  CheckEq(VaultShortUrl('git@github.com:a/b.git'), 'git@github.com:a/b.git', 'not a web URL: as it is');

  CheckEq(VaultResultTitle('SuperObject', 'superobject', 'JSON', '1.2'),
    'SuperObject' + META_SEP + 'JSON' + META_SEP + 'v1.2', 'name, category, version');
  CheckEq(VaultResultTitle('', 'x-lib', '', 'v2.0'), 'x-lib' + META_SEP + 'v2.0', 'the slug; a v not doubled');
  CheckEq(VaultResultTitle('X', 'x', '', 'vNext'), 'X' + META_SEP + 'vvNext', 'a v that isn''t a version prefix stays');
  CheckEq(VaultResultLine('  Fast'#10'JSON  ', 'https://g.com/a'), 'Fast JSON', 'the summary on one line');
  CheckEq(VaultResultLine('', 'https://github.com/a/b.git'), 'github.com/a/b', 'no summary: the short repo');
  CheckEq(VaultCountText(0, 'zz'), 'No entries match "zz"', 'none');
  CheckEq(VaultCountText(1, 'json'), '1 entry for "json"', 'one');
  CheckEq(VaultCountText(12, 'json'), '12 entries for "json"', 'many');

  E := Default(TVaultEntry);
  E.Slug := 'superobject';
  CheckEq(VaultEntryName(E), 'superobject', 'no name: the slug');
  CheckEq(VaultEntryMeta(E), '', 'nothing to tag');
  E.DisplayName := 'SuperObject';
  E.Category := 'JSON';
  E.LatestVersion := '1.2';
  CheckEq(VaultEntryMeta(E), 'JSON' + META_SEP + 'v1.2', 'category and version');
  E.Suspicious := True;
  CheckEq(VaultEntryMeta(E), 'JSON' + META_SEP + 'v1.2' + META_SEP + 'Flagged', 'flagged');
  Check(Pos('flagged this entry', VaultEntryNote(E)) > 0, 'a flagged entry''s note');
  E.Blocked := True;
  CheckEq(VaultEntryMeta(E), 'JSON' + META_SEP + 'v1.2' + META_SEP + 'Blocked', 'blocked wins');
  CheckEq(VaultEntryNote(E), 'pasclaw.dev has blocked this entry, so Build With is off. Do not install it.', 'a blocked entry''s note');
  E.Blocked := False;
  E.Suspicious := False;
  CheckEq(VaultEntryNote(E), '', 'nothing to warn about');

  E.Summary := 'Fast JSON.';
  E.RepoUrl := 'https://github.com/a/so';
  E.HomepageUrl := 'https://github.com/a/so';
  E.License := 'MIT';
  E.ViewCount := 1234567;
  T := VaultEntryText(E);
  Check(Pos('Fast JSON.'#10#10, T) = 1, 'the summary first');
  Check(Pos('Repository       https://github.com/a/so'#10, T) > 0, 'a fact, its name padded');
  Check(Pos('Homepage', T) = 0, 'a homepage that is the repository: once');
  Check(Pos('Views            1,234,567', T) > 0, 'views grouped');
  Check(Pos('Slug             superobject', T) > 0, 'the slug');
  Check(Pos('Install', T) = 0, 'no install snippet: no heading');
  E.HomepageUrl := 'https://so.dev';
  E.ViewCount := 0;
  E.InstallSnippet := 'boss install so';
  E.DescriptionMarkdown := 'Use **TSuperObject** for [docs](https://so.dev).';
  T := VaultEntryText(E);
  Check(Pos('Homepage         https://so.dev', T) > 0, 'a homepage of its own');
  Check(Pos('Views', T) = 0, 'no views: left out');
  Check(Pos('    boss install so', T) > 0, 'the snippet as code');
  Check(Pos('Use TSuperObject for docs (https://so.dev).', T) > 0, 'the description read, not its Markdown');
  Check(Pos('**', T) = 0, 'no Markdown markers left');
  Check(T[Length(T)] <> #10, 'no trailing blank line');
  E := Default(TVaultEntry);
  E.Slug := 'x';
  CheckEq(VaultEntryText(E), 'Slug             x', 'an entry with only a slug');

  E := Default(TVaultEntry);
  E.Slug := 'so';
  E.DisplayName := 'SuperObject';
  E.RepoUrl := 'https://g.com/so';
  E.InstallSnippet := 'boss install so';
  E.DescriptionMarkdown := '# SO';
  CheckEq(VaultBuildContext(E), '# SuperObject'#10'Repo: https://g.com/so'#10#10'Install:'#10'```'#10 +
    'boss install so'#10'```'#10#10'# SO', 'the reference attached');
  E.RepoUrl := '';
  E.InstallSnippet := '';
  E.DescriptionMarkdown := '';
  E.Summary := 'Fast.';
  CheckEq(VaultBuildContext(E), '# SuperObject'#10#10'Fast.', 'no repo or install: the summary');
  CheckEq(VaultBuildPrompt(E), 'Help me build a small Object Pascal example using SuperObject. ' +
    'Use the attached library reference for install/setup.', 'the prompt');
end;

function Wf(const Id, Name: string; Nodes: Integer): TWorkflowSummary;
begin
  Result := Default(TWorkflowSummary);
  Result.Id := Id;
  Result.Name := Name;
  Result.Nodes := Nodes;
end;

procedure TestWorkflow;
var
  L: TWorkflowSummaries;
  W: TWorkflowSummary;
begin
  WriteLn('the Workflow tab');
  CheckEq(WorkflowToolName('digest'), 'wf_digest', 'a plain id');
  CheckEq(WorkflowToolName('my flow.v2'), 'wf_my_flow_v2', 'a space and a dot made _');
  CheckEq(WorkflowToolName('a-b_c9'), 'wf_a-b_c9', '- _ and digits kept');
  CheckEq(WorkflowToolName(StringOfChar('x', 80)), 'wf_' + StringOfChar('x', 61), 'at most 64');

  SetLength(L, 4);
  L[0] := Wf('b', 'beta', 1);
  L[1] := Wf('a2', 'Alpha', 1);
  L[2] := Wf('zeta', '', 1);
  L[3] := Wf('a1', 'alpha', 1);
  SortWorkflowsByName(L);
  CheckEq(L[0].Id + ',' + L[1].Id + ',' + L[2].Id + ',' + L[3].Id, 'a1,a2,b,zeta',
    'by name, case ignored, then id; no name sorts by its id');

  CheckEq(WorkflowSummaryText(0, 0), 'No workflows yet', 'none');
  CheckEq(WorkflowSummaryText(1, 0), '1 workflow', 'one');
  CheckEq(WorkflowSummaryText(4, 1), '4 workflows' + META_SEP + '1 waiting for approval', 'saved and waiting');
  CheckEq(WorkflowSummaryText(0, 2), '0 workflows' + META_SEP + '2 waiting for approval', 'only waiting');

  W := Wf('digest', 'Daily digest', 3);
  CheckEq(WorkflowRowTitle(W), 'Daily digest' + META_SEP + '3 steps', 'a row''s title');
  CheckEq(WorkflowRowTitle(Wf('x', '', 1)), 'x' + META_SEP + '1 step', 'no name: the id; one step');
  CheckEq(WorkflowRowLine(W), 'wf_digest', 'no description: the tool name');
  W.Description := 'Mail'#10'me the news';
  CheckEq(WorkflowRowLine(W), 'wf_digest' + META_SEP + 'Mail me the news', 'tool name and description on one line');

  W := Wf('digest', 'Digest', 2);
  CheckEq(WorkflowPendingTitle(W), 'Digest' + META_SEP + '2 steps', 'a new one');
  W.Replaces := True;
  CheckEq(WorkflowPendingTitle(W), 'Digest' + META_SEP + '2 steps' + META_SEP + 'Replaces the saved one', 'one that replaces');
  CheckEq(WorkflowPendingLine(W), 'No steps', 'nothing to show');
  W.Steps := WorkflowStepsLine(['fetch', 'sum'], ['web_fetch', 'llm']);
  CheckEq(W.Steps, 'fetch: web_fetch' + META_SEP + 'sum: llm', 'the steps');
  CheckEq(WorkflowPendingLine(W), 'fetch: web_fetch' + META_SEP + 'sum: llm', 'its steps');
  W.Missing := 'replicate, github__search';
  CheckEq(WorkflowPendingLine(W), 'Missing here: replicate, github__search' + META_SEP +
    'fetch: web_fetch' + META_SEP + 'sum: llm', 'what is missing first');
  CheckEq(WorkflowStepsLine(['a', 'b'], ['x']), 'a: x' + META_SEP + 'b', 'a step without a tool');
  CheckEq(WorkflowStepsLine(['a', 'b'], ['x', '']), 'a: x' + META_SEP + 'b', 'a step whose tool is empty');
  W.Steps := '';
  CheckEq(WorkflowPendingLine(W), 'Missing here: replicate, github__search', 'missing tools and no steps: not "No steps"');

  CheckEq(WorkflowStateText(True, True), 'Unsaved changes', 'changed');
  CheckEq(WorkflowStateText(True, False), 'Unsaved changes', 'a new one, changed');
  CheckEq(WorkflowStateText(False, True), 'Saved', 'saved');
  CheckEq(WorkflowStateText(False, False), 'New, not saved', 'new');
  CheckEq(WorkflowLeaveText(' digest '), 'The workflow digest has unsaved changes.', 'named');
  CheckEq(WorkflowLeaveText(''), 'This new workflow isn''t saved.', 'unnamed');
  CheckEq(WorkflowSaveFailText('validation failed', 'node "x": unknown tool'),
    'Couldn''t save: node "x": unknown tool', 'the detail over the error');
  CheckEq(WorkflowSaveFailText('HTTP 500', ''), 'Couldn''t save: HTTP 500', 'the error');
  CheckEq(WorkflowSaveFailText('', ' '), 'Couldn''t save.', 'nothing said');
end;

function Txts(const A: array of string): TTextArray;
var
  i: Integer;
begin
  SetLength(Result, Length(A));
  for i := 0 to High(A) do
    Result[i] := A[i];
end;

function Shown(const V: TBoolArray): string;
var
  i: Integer;
begin
  Result := '';
  for i := 0 to High(V) do
    if V[i] then
      Result := Result + '1'
    else
      Result := Result + '0';
end;

procedure TestSettings;
var
  P, T: TTextArray;
begin
  WriteLn('the Settings tab');
  Check(CONFIG_SECTION_TITLES[0] = 'Models & providers', 'the web UI''s first section');
  Check(CONFIG_SECTION_TITLES[CONFIG_SECTION_COUNT] = 'Other', 'Other last');
  Check(ConfigSectionOf('') = -1, 'the root: no section');
  Check(ConfigSectionOf('default_model') = 0, 'a model key');
  Check(ConfigSectionOf('auto_router/easy_model') = 0, 'by its first segment');
  Check(ConfigSectionOf('sandbox/allow_read_paths/2') = 2, 'tools and sandbox');
  Check(ConfigSectionOf('mcp_servers/0/env') = 4, 'MCP servers');
  Check(ConfigSectionOf('crons') = 7, 'scheduling');
  Check(ConfigSectionOf('database') = 10, 'advanced');
  Check(ConfigSectionOf('mcp') = CONFIG_SECTION_COUNT, 'a key that only starts a known one: Other');
  Check(ConfigSectionOf('brand_new_key') = CONFIG_SECTION_COUNT, 'an unknown key: Other');

  P := Txts(['', 'auto_router', 'auto_router/easy_model', 'auto_router/enabled', 'sandbox',
    'sandbox/allow_read_paths', 'sandbox/allow_read_paths/0', 'default_model']);
  T := Txts(['(root)', 'auto_router', 'easy_model "haiku"', 'enabled true', 'sandbox',
    'allow_read_paths', '[0] "/srv/data"', 'default_model "opus"']);
  CheckEq(Shown(ConfigVisibleNodes(P, T, '', -1)), '11111111', 'no filter: everything');
  CheckEq(Shown(ConfigVisibleNodes(P, T, '', 0)), '01110001', 'a section: its keys, not the root');
  CheckEq(Shown(ConfigVisibleNodes(P, T, 'EASY', -1)), '01100000', 'a match and its parent, case ignored');
  CheckEq(Shown(ConfigVisibleNodes(P, T, 'auto_router.easy', -1)), '01100000', 'a dotted path matches');
  CheckEq(Shown(ConfigVisibleNodes(P, T, 'sandbox', -1)), '00001110', 'a match keeps what is inside it');
  CheckEq(Shown(ConfigVisibleNodes(P, T, '/srv', -1)), '00001110', 'a value matches; its ancestors show');
  CheckEq(Shown(ConfigVisibleNodes(P, T, 'opus', 2)), '00000000', 'a match outside the section: hidden');
  CheckEq(Shown(ConfigVisibleNodes(P, T, 'zzz', -1)), '00000000', 'nothing matches');
  CheckEq(Shown(ConfigVisibleNodes(Txts(['providers', 'providers/0', 'providers/0/name']),
    Txts(['providers', '[0] {"kind":"openrouter"}', 'name "main"']), 'openrouter', -1)), '111',
    'an entry matched by its value keeps what is inside it');
  CheckEq(Shown(ConfigVisibleNodes(Txts(['sandbox', 'sandbox_x']), Txts(['', '']), 'sandbox_x', -1)), '01',
    'a key that starts another isn''t its parent');

  CheckEq(ConfigParentPath('a/b/0'), 'a/b', 'a parent');
  CheckEq(ConfigParentPath('a'), '', 'a top key: the root');
  CheckEq(ConfigParentPath(''), '', 'the root');
  Check(ConfigPickPath(P, 'auto_router/easy_model') = 2, 'kept where it was');
  Check(ConfigPickPath(Txts(['', 'sandbox']), 'sandbox/allow_read_paths/3') = 1, 'gone: its nearest ancestor');
  Check(ConfigPickPath(Txts(['x']), 'y/z') = -1, 'nothing to go to');
  Check(ConfigPickPath(Txts(['x', '']), 'y/z') = 1, 'the root when shown');

  Check(ConfigIsModelPath('default_model'), 'the default model');
  Check(ConfigIsModelPath('auto_router/easy_model'), 'the router''s easy model');
  Check(ConfigIsModelPath('providers/3/model'), 'a provider''s model, any index');
  Check(ConfigIsModelPath('decision_models/backends/0/model'), 'a decision backend''s model');
  Check(not ConfigIsModelPath('providers/x/model'), 'not an index');
  Check(not ConfigIsModelPath('rerank_model'), 'a reranker is not a chat model');
  Check(not ConfigIsModelPath('providers/0'), 'a provider, not its model');
  Check(not ConfigIsModelPath('advisor/model/0'), 'deeper than a model');

  CheckEq(ConfigCountText(340, 340), '340 entries', 'all');
  CheckEq(ConfigCountText(12, 340), '12 of 340 entries', 'some');
  CheckEq(ConfigCountText(1, 1), '1 entry', 'one');
  CheckEq(ConfigStateText(False, True), 'config.json not loaded yet', 'not loaded');
  CheckEq(ConfigStateText(True, True), 'Unsaved changes: Save sends them', 'changed');
  CheckEq(ConfigStateText(True, False), 'As saved in config.json', 'as saved');
end;

procedure TestBackground;
var
  J: TBgJob;
begin
  WriteLn('the Background tab');
  CheckEq(BgDurationText(45), '45s', 'seconds');
  CheckEq(BgDurationText(-3), '0s', 'never negative');
  CheckEq(BgDurationText(125), '2m 05s', 'minutes, seconds padded');
  CheckEq(BgDurationText(600), '10m 00s', 'whole minutes');
  CheckEq(BgDurationText(3725), '1h 02m', 'hours, minutes padded');
  CheckEq(BgStateLabel('running', False), 'Running', 'running');
  CheckEq(BgStateLabel('running', True), 'Stopping', 'cancelled, still finishing');
  CheckEq(BgStateLabel('done', True), 'Done', 'stopping only while running');
  CheckEq(BgStateLabel('cancelled', False), 'Cancelled', 'cancelled');
  CheckEq(BgStateLabel('queued', False), 'Queued', 'a state not known yet: capitalised');

  J := Default(TBgJob);
  J.ExitCode := -1;
  J.Handle := 'bg_7';
  J.Kind := 'subagent';
  J.State := 'running';
  J.ElapsedSec := 125;
  J.Prompt := 'Find the'#10'release notes';
  CheckEq(BgJobTitle(J), 'Subagent' + META_SEP + 'Running' + META_SEP + '2m 05s', 'a subagent with no agent name');
  J.Agent := 'researcher';
  CheckEq(BgJobTitle(J), 'researcher' + META_SEP + 'Running' + META_SEP + '2m 05s', 'named');
  CheckEq(BgJobLine(J), 'Find the release notes', 'running: what it was asked, on one line');
  J.ResultPreview := 'partial';
  CheckEq(BgJobLine(J), 'Find the release notes', 'running: not a partial result');
  J.State := 'done';
  CheckEq(BgJobLine(J), 'partial', 'done: what came of it');
  J.State := 'failed';
  J.Error := 'model refused';
  CheckEq(BgJobLine(J), 'Failed: model refused', 'failed: why');
  J := Default(TBgJob);
  J.ExitCode := -1;
  J.Kind := 'shell';
  J.State := 'running';
  J.Prompt := 'make test';
  CheckEq(BgJobTitle(J), 'Shell' + META_SEP + 'Running' + META_SEP + '0s', 'a command');
  CheckEq(BgJobLine(J), '$ make test', 'the command');

  J.Handle := 'bg_3';
  CheckEq(BgJobFacts(J), 'bg_3' + META_SEP + 'no chat', 'running, no chat: nothing about delivery');
  J.State := 'done';
  J.Session := 'abc';
  J.StartedAt := '10:00';
  J.FinishedAt := '10:02';
  J.ExitCode := 0;
  CheckEq(BgJobFacts(J), 'bg_3' + META_SEP + 'chat abc' + META_SEP + 'started 10:00' + META_SEP +
    'finished 10:02' + META_SEP + 'exit code 0' + META_SEP + 'its chat hasn''t read the result yet',
    'finished: times, exit code 0 shown, not delivered');
  J.Delivered := True;
  J.ExitCode := -1;
  J.ContinuedBy := 'bg_4';
  CheckEq(BgJobFacts(J), 'bg_3' + META_SEP + 'chat abc' + META_SEP + 'started 10:00' + META_SEP +
    'finished 10:02' + META_SEP + 'its chat has the result' + META_SEP + 'continued by bg_4',
    'delivered, continued');
  { a follow-up run, and a mode worth saying: build is not, SPACE in capitals }
  J.Run := 2;
  J.Mode := 'space';
  CheckEq(BgJobFacts(J), 'bg_3' + META_SEP + 'chat abc' + META_SEP + 'started 10:00' + META_SEP +
    'finished 10:02' + META_SEP + 'its chat has the result' + META_SEP + 'continued by bg_4' +
    META_SEP + 'run 2' + META_SEP + 'SPACE mode', 'run and mode');
  J.Run := 1;
  J.Mode := 'build';
  CheckEq(BgJobFacts(J), 'bg_3' + META_SEP + 'chat abc' + META_SEP + 'started 10:00' + META_SEP +
    'finished 10:02' + META_SEP + 'its chat has the result' + META_SEP + 'continued by bg_4',
    'a first run in build mode: neither is said');

  CheckEq(BgSummaryText(0, 0, False), 'No background jobs', 'none');
  CheckEq(BgSummaryText(0, 0, True), 'No background jobs in this chat', 'none in this chat');
  CheckEq(BgSummaryText(3, 1, False), '3 jobs' + META_SEP + '1 running', 'some running');
  CheckEq(BgSummaryText(1, 0, True), '1 job', 'one, done');

  CheckEq(BgTranscriptEntry('system', 'You are', '', []), '', 'the system prompt left out');
  CheckEq(BgTranscriptEntry('user', ' Find it ', '', []), '> Find it', 'the task');
  CheckEq(BgTranscriptEntry('assistant', 'Looking.', '', ['web_search("x")', 'read_file("a")']),
    'Looking.'#10'  -> web_search("x")'#10'  -> read_file("a")', 'a reply and its calls');
  CheckEq(BgTranscriptEntry('assistant', '', '', ['ls()']), '  -> ls()', 'calls alone');
  CheckEq(BgTranscriptEntry('tool', 'long'#10'output', 'ls: 3 files', []), '  <- ls: 3 files', 'a result''s line');
  CheckEq(BgTranscriptEntry('tool', 'raw'#10'out', '', []), '  <- raw out', 'no line: the content, on one line');

  CheckEq(BgMessageReplyText(202, 'bg_9', ''), 'Sent. It continues as a new job, bg_9.', 'started');
  CheckEq(BgMessageReplyText(409, '', ''), 'Not sent: the job is still running.', 'still running');
  CheckEq(BgMessageReplyText(409, '', 'no agent named x'), 'Not sent: no agent named x', 'the route''s reason');
  Check(Pos('as many background jobs as allowed', BgMessageReplyText(429, '', 'cap')) > 0, 'at the cap');
  CheckEq(BgMessageReplyText(500, '', ''), 'Not sent (HTTP 500).', 'anything else');
end;

procedure TestContext;
var
  Steps: TChecklistItems;
begin
  WriteLn('chat''s Context panel');
  CheckEq(FmtTokens(950), '950', 'under a thousand');
  CheckEq(FmtTokens(1000), '1k', 'a thousand, no .0');
  CheckEq(FmtTokens(1249), '1.2k', 'one decimal');
  CheckEq(FmtTokens(1250), '1.3k', 'half up');
  CheckEq(FmtTokens(12400), '12k', 'tens of thousands');
  CheckEq(FmtTokens(999400), '999k', 'just under a million');
  CheckEq(FmtTokens(1500000), '1.5M', 'millions');
  CheckEq(FmtTokens(2000000), '2M', 'whole millions');
  CheckEq(TokenPercent(5, 0), '', 'no whole');
  CheckEq(TokenPercent(1, 10000), '<0.1%', 'a sliver');
  CheckEq(TokenPercent(0, 100), '0%', 'nothing');
  CheckEq(TokenPercent(25, 1000), '2.5%', 'a decimal under 10%');
  CheckEq(TokenPercent(30, 1000), '3%', 'no .0');
  CheckEq(TokenPercent(126, 1000), '13%', 'whole above 10%');
  Steps := ParseChecklist('- [x] read the code'#10'- [ ] write the fix'#13#10 +
    '* [X]  run the tests '#10'not a step'#10'- [y] bad mark'#10'- [ ]'#10'  - [ ] indented');
  Check(Length(Steps) = 4, 'a checklist: its four steps, other lines skipped');
  if Length(Steps) = 4 then
  begin
    CheckEq(Steps[0].Text, 'read the code', 'a done step''s text');
    Check(Steps[0].Done and not Steps[1].Done and Steps[2].Done and not Steps[3].Done,
      'x and X are done, a space is open');
    CheckEq(Steps[2].Text, 'run the tests', 'a * bullet, its text trimmed');
    CheckEq(Steps[3].Text, 'indented', 'an indented step');
  end;
  Check(Length(ParseChecklist('')) = 0, 'no checklist, no steps');
  CheckEq(TurnStatusText('', 0), 'Thinking' + TEXT_ELLIPSIS, 'a turn waiting on the model');
  CheckEq(TurnStatusText('', 2999), 'Thinking' + TEXT_ELLIPSIS, 'no clock under 3 seconds');
  CheckEq(TurnStatusText('fs_read', 12400), 'Running fs_read' + TEXT_ELLIPSIS + META_SEP + '12s', 'a tool running, with the seconds');
  CheckEq(TurnStatusText('', 65000), 'Thinking' + TEXT_ELLIPSIS + META_SEP + '1m 05s', 'minutes and padded seconds');
  Check(Abs(ThinkingDotOpacity(0, 0) - 0.25) < 0.001, 'a dot starts at rest');
  Check(Abs(ThinkingDotOpacity(480, 0) - 1) < 0.001, 'full at 40% of the cycle');
  Check(Abs(ThinkingDotOpacity(480 + 150, 1) - 1) < 0.001, 'the next dot 0.15 s behind');
  Check(Abs(ThinkingDotOpacity(100, 2) - 0.25) < 0.001, 'a dot not started yet rests');
  Check(Abs(ThinkingDotOpacity(1000, 0) - 0.25) < 0.001, 'back at rest from 80% of the cycle');
  Check(Abs(ThinkingDotOpacity(1200 + 480, 0) - 1) < 0.001, 'and again the next cycle');
  Check((ThinkingDotOpacity(240, 0) > 0.25) and (ThinkingDotOpacity(240, 0) < 1), 'rising in between');
  CheckEq(ContextGlance(12400, 200000), '12k' + META_SEP + '6.2%', 'the glance');
  CheckEq(ContextGlance(12400, 0), '12k', 'no window');
  CheckEq(ContextTotalText(12400, 200000, 'config'), '12k of 200k tokens' + META_SEP + '6.2%', 'against the window');
  CheckEq(ContextTotalText(12400, 80000, 'compaction'), '12k tokens' + META_SEP + 'window unknown, compacts at 80k (16%)',
    'no window known: where it compacts, not a window');
  CheckEq(ContextTotalText(12400, 0, 'unknown'), '12k tokens', 'nothing to measure against');
  CheckEq(ContextCategoryLine('System prompt', 4210, 200000), 'System prompt' + META_SEP + '4,210 tokens' + META_SEP + '2.1%', 'a part');
  CheckEq(ContextCategoryLine('Tools', 4210, 0), 'Tools' + META_SEP + '4,210 tokens', 'no whole');
  CheckEq(ContextNoteText('config', 200000, True, 150000, 12000, 138000),
    'PasClaw summarises older messages once a call sends more than 150k: 12k counted now, 138k to go.', 'compaction ahead');
  CheckEq(ContextNoteText('config', 200000, True, 150000, 151000, 0),
    'PasClaw summarises older messages once a call sends more than 150k: 151k counted now, so the next turn compacts.', 'compaction next');
  CheckEq(ContextNoteText('unknown', 0, False, 0, 0, 0),
    'No context window is set for this model and compaction is off.', 'nothing known');
  Check(Pos('Window unknown, so compaction is at 80k. Set context_window', ContextNoteText('compaction', 80000, True, 80000, 10, 79990)) = 1,
    'the note says, briefly, that the window is unknown and what to set');
  CheckEq(ContextNoteText('config', 200000, False, 0, 0, 0), '', 'a window, compaction off: nothing to add');
end;

procedure TestFooterAndWindow;
begin
  WriteLn('chat''s footer, the window');
  CheckEq(ChatFooterText(0, 0, 0, True), 'New chat', 'a new chat');
  CheckEq(ChatFooterText(0, 0, 0, False), '0 turns', 'a saved chat with no turns');
  CheckEq(ChatFooterText(1, 0, 0, False), '1 turn', 'one turn');
  CheckEq(ChatFooterText(4, 0, 0, False), '4 turns', 'no zero counts');
  CheckEq(ChatFooterText(4, 2, 1, False), '4 turns' + META_SEP + '2 queued' + META_SEP + '1 attachment',
    'what is waiting');
  CheckEq(ChatFooterText(0, 0, 3, True), 'New chat' + META_SEP + '3 attachments', 'a new chat with files');
  CheckEq(IntToStr(StudioWindowSide(1920, 1180, 1600)), '1600', 'a wide screen: the ceiling');
  CheckEq(IntToStr(StudioWindowSide(1440, 1180, 1600)), '1224', '85% of a laptop');
  CheckEq(IntToStr(StudioWindowSide(1280, 1180, 1600)), '1180', 'never below the floor');
  CheckEq(IntToStr(StudioWindowSide(1024, 1180, 1600)), '1024', 'never more than the screen');
  CheckEq(IntToStr(StudioWindowSide(0, 1180, 1600)), '1180', 'unknown screen: the floor');
end;

procedure TestWindowSizes;
const
  TABS: array[0..4] of Integer = (60, 80, 40, 70, 90);   { 340 in all }
  FULL: TChatBarWidths = (82, 150, 78, 76, 78, 86, 150);
  ICON: TChatBarWidths = (34, 70, 34, 76, 34, 34, 0);
var
  S: TSplitPlan;
  C: TNavCaret;
  D: TDetailsPlan;
  N: TSessionsPlan;
  SS: TSessionsState;
  B: TChatBarFit;
  R, Saved: TWinRect;
  One: array[0..0] of TWinRect;
  Two: array[0..1] of TWinRect;
  None: array of TWinRect;
  H: TShortPlan;
  P: TChatBarPart;
  Total: Integer;

  function Rect(L, T, W, Ht: Integer): TWinRect;
  begin
    Result.Left := L; Result.Top := T; Result.Width := W; Result.Height := Ht;
  end;

  function Shows(const F: TChatBarFit): string;
  var
    Q: TChatBarPart;
  begin
    Result := '';
    for Q := Low(TChatBarPart) to High(TChatBarPart) do
      if F.Shown[Q] then Result := Result + '1' else Result := Result + '0';
    if F.Icons then Result := Result + ' icons';
  end;

  function RectText(const X: TWinRect): string;
  begin
    Result := Format('%d,%d %dx%d', [X.Left, X.Top, X.Width, X.Height]);
  end;

begin
  { the Logs bar: one row, two rows, narrower boxes, then no count }
  Check(LogsBarPlan(854).Rows = 1, 'logs one row');
  Check((LogsBarPlan(900).CheckW = 104) and (LogsBarPlan(900).CountW = 170), 'logs one row sizes');
  Check(LogsBarPlan(853).Rows = 2, 'logs two rows');
  Check((LogsBarPlan(694).CheckW = 104) and (LogsBarPlan(694).CountW = 170), 'logs two rows full');
  Check((LogsBarPlan(693).CheckW = 92) and (LogsBarPlan(693).CountW = 170), 'logs narrower boxes');
  Check(LogsBarPlan(600).CountW = 600 - 384 - 84 - 8, 'logs count shrinks');
  Check(LogsBarPlan(566).CountW = 90, 'logs count kept at 566');
  Check((LogsBarPlan(565).CountW = 0) and (LogsBarPlan(565).CheckW = 104), 'logs count dropped');
  Check(LogsBarPlan(456).CheckW = 89, 'logs boxes at 456');
  Check(4 * (LogsBarPlan(456).CheckW + 4) + 84 <= 456, 'logs boxes fit at 456');
  Check(LogsBarPlan(200).CheckW = 72, 'logs boxes floor');
  { a fixed block in a pane }
  Check(FlexBlockH(600, 190, 62, 45) = 190, 'flex want');
  Check(FlexBlockH(300, 190, 62, 45) = 135, 'flex share');
  Check(FlexBlockH(100, 190, 62, 45) = 62, 'flex min');
  { the breakpoints themselves, by number: the docs and the web UI name them }
  Check((WIN_MIN_W = 480) and (WIN_MIN_H = 400), 'the least window is 480 by 400');
  Check((WindowClassOf(559) = wcNarrow) and (WindowClassOf(560) = wcCompact), 'narrow ends at 560');
  Check((WindowClassOf(819) = wcCompact) and (WindowClassOf(820) = wcMedium), 'compact ends at 820');
  Check((WindowClassOf(1099) = wcMedium) and (WindowClassOf(1100) = wcWide), 'medium ends at 1100');
  Check(WindowIsShort(519) and not WindowIsShort(520), 'short ends at 520');
  Check(SettingsNavIsCombo(759) and not SettingsNavIsCombo(760), 'the settings list is a box under 760');
  Check(SettingsRowsStacked(559) and not SettingsRowsStacked(560), 'settings rows stack under 560');
  Check(SplitPlan(780, 336, 340, 210, 440).ListSize = 340, 'short, the detail at its own minimum: the list at its width');
  Check(DetailsPlan(785, 360, 300, 400, 24).Width = 360, 'Details never wider than asked');
  Check(SessionsPlan(1280, 100).Width = 220, 'the sessions column is at least 220');
  Check(SessionsPlan(300, 400).Width = 260, 'the drawer is at least 260');
  Check(FlexBlockH(382, 190, 62, 50) = 190, 'flex: one over its want is its want');
  Check(FlexBlockH(122, 190, 62, 50) = 62, 'flex: one under its least is its least');
  CheckEq(RectText(PlaceWindow(Rect(900, 50, 200, 100), [Rect(0, 0, 1000, 800), Rect(1000, 0, 1000, 800)], 100, 100)),
    '800,50 200x100', 'half on each screen: the first');
  CheckEq(RectText(PlaceWindow(Rect(5000, 5000, 200, 100), [Rect(0, 0, 1000, 800), Rect(1000, 0, 1000, 800)], 100, 100)),
    '800,700 200x100', 'on no screen: the first');
  CheckEq(RectText(PlaceWindow(Rect(10, 0, 500, 801), [Rect(0, 0, 1000, 800)], 100, 100)),
    '10,0 500x800', 'one too tall: the screen''s height');
  { a form row's input }
  Check(FormInputW(600, 122, 0, 360, 80) = 360, 'input natural');
  Check(FormInputW(400, 122, 0, 360, 80) = 278, 'input clamped');
  Check(FormInputW(400, 122, 48, 360, 80) = 230, 'input beside a button');
  Check(FormInputW(150, 122, 0, 360, 80) = 80, 'input floor');
  Check(FormInputW(150, 122, 0, 60, 80) = 60, 'input floor under want');
  WriteLn('window sizes');
  Check(WindowClassOf(1600) = wcWide, '1600: wide');
  Check(WindowClassOf(WIN_MEDIUM_W) = wcWide, 'the medium edge itself is wide');
  Check(WindowClassOf(WIN_MEDIUM_W - 1) = wcMedium, 'one under: medium');
  Check(WindowClassOf(1024) = wcMedium, '1024: medium');
  Check(WindowClassOf(WIN_COMPACT_W) = wcMedium, 'the compact edge itself is medium');
  Check(WindowClassOf(800) = wcCompact, '800: compact');
  Check(WindowClassOf(WIN_NARROW_W) = wcCompact, 'the narrow edge itself is compact');
  Check(WindowClassOf(480) = wcNarrow, '480: narrow');
  Check(WindowIsShort(420) and not WindowIsShort(WIN_SHORT_H), 'short is under the edge');
  Check(SettingsNavIsCombo(640) and not SettingsNavIsCombo(WIN_SETTINGS_COMBO_W),
    'Settings'' sections: a choice box under 760');
  Check(SettingsRowsStacked(456) and not SettingsRowsStacked(WIN_SETTINGS_STACK_W),
    'Settings'' rows: label above under 560');
  Check(WIN_MIN_W <= 480, 'the 480 the web UI works at is promised');

  { the header's tabs }
  CheckEq(IntToStr(NavTabsShown(TABS, 340, 50)), '5', 'they all fit: all, and no More');
  CheckEq(IntToStr(NavTabsShown(TABS, 339, 50)), '4', 'one px short: those that fit beside More');
  CheckEq(IntToStr(NavTabsShown(TABS, 299, 50)), '3', 'More''s own width counts');
  CheckEq(IntToStr(NavTabsShown(TABS, 230, 50)), '3', '60+80+40+50 = 230 fits exactly');
  CheckEq(IntToStr(NavTabsShown(TABS, 229, 50)), '2', 'and not in 229');
  CheckEq(IntToStr(NavTabsShown(TABS, 20, 50)), '1', 'never none');
  CheckEq(IntToStr(NavTabsShown([], 100, 50)), '0', 'no tabs');

  { list beside detail }
  S := SplitPlan(1256, 600, 340, 210, 440);
  Check((not S.Stacked) and (S.ListSize = 340), 'room for both: side by side at the list''s width');
  S := SplitPlan(779, 600, 340, 210, 440);
  Check(S.Stacked and (S.ListSize = 210), 'detail squeezed: stacked, the list at its height');
  S := SplitPlan(779, 440, 340, 210, 440);
  Check(S.Stacked and (S.ListSize = 184), 'not much height: 42% of it at most');
  S := SplitPlan(579, 100, 340, 210, 440);
  Check(S.Stacked and (S.ListSize = 96), 'never under 96');
  { a short window has no height to stack in: side by side while the detail
    keeps 240 }
  Check(not SplitPlan(779, 419, 340, 210, 440).Stacked, 'short: side by side on less');
  Check(SplitPlan(779, 420, 340, 210, 440).Stacked, 'short starts under 420');
  Check(not SplitPlan(580, 336, 340, 210, 440).Stacked, 'short: the detail at 240');
  Check(SplitPlan(579, 336, 340, 210, 440).Stacked, 'short: under 240 it stacks');
  Check(SplitPlan(616, 336, 340, 210, 440).ListSize = 258, 'short: the list at 42% of the width');
  Check(SplitPlan(779, 336, 340, 210, 440).ListSize = 327, 'short: 42% again');
  Check(SplitPlan(1256, 336, 340, 210, 440).ListSize = 340, 'short and wide: the list at its width');
  Check(SplitPlan(460, 336, 220, 210, 440).ListSize = 200, 'short: the list never under 200');
  Check(SplitPlan(400, 336, 300, 210, 200).Stacked, 'short never asks for more than the page does');
  Check(not SplitPlan(500, 336, 300, 210, 200).Stacked, 'short: a page''s own smaller minimum holds');
  Check(not SplitPlan(780, 600, 340, 210, 440).Stacked,
    'the edge: the detail keeps exactly its minimum');

  { Details }
  D := DetailsPlan(1200, 336, 240, 480, 24);
  Check(D.Docked and (D.Width = 336), 'wide: docked at its own width');
  D := DetailsPlan(800, 336, 240, 480, 24);
  Check(D.Docked and (D.Width = 296), 'narrower: docked, what the chat leaves');
  D := DetailsPlan(744, 336, 240, 480, 24);
  Check(D.Docked and (D.Width = 240), 'down to its minimum');
  D := DetailsPlan(743, 336, 240, 480, 24);
  Check((not D.Docked) and (D.Width = 336), 'one less: it floats, at its own width');
  D := DetailsPlan(300, 336, 240, 480, 24);
  Check((not D.Docked) and (D.Width = 264), 'floating on a phone width: 88% of it');
  D := DetailsPlan(0, 336, 240, 480, 24);
  Check(D.Docked and (D.Width = 336), 'not laid out yet: as wide');

  { sessions }
  N := SessionsPlan(1600, 280);
  Check((not N.Drawer) and (N.Width = 280), 'wide: a column at its width');
  N := SessionsPlan(1600, 900);
  Check(N.Width = 420, 'never over 420');
  N := SessionsPlan(900, 400);
  Check((not N.Drawer) and (N.Width = 306), 'or 34% of the window');
  N := SessionsPlan(WIN_COMPACT_W - 1, 100);
  Check(N.Drawer and (N.Width = 260), 'compact: a drawer, 260 at least');
  N := SessionsPlan(480, 600);
  Check(N.Drawer and (N.Width = 432), 'a drawer leaves 48 of the chat showing');
  N := SessionsPlan(WIN_COMPACT_W, 280);
  Check(not N.Drawer, 'the compact edge itself: still a column');

  { the chat's toolbar }
  Total := 0;
  for P := Low(TChatBarPart) to High(TChatBarPart) do
    Total := Total + FULL[P] + 8;
  B := ChatBarFit(Total, 8, FULL, ICON);
  CheckEq(Shows(B), '1111111', 'room: everything, in words');
  B := ChatBarFit(Total - 1, 8, FULL, ICON);
  CheckEq(Shows(B), '1111110', 'one px short: the summary goes first');
  B := ChatBarFit(Total - 158 - 1, 8, FULL, ICON);
  CheckEq(Shows(B), '1111110 icons', 'then signs for words');
  B := ChatBarFit(34 + 70 + 34 + 76 + 34 + 34 + 6 * 8 - 1, 8, FULL, ICON);
  CheckEq(Shows(B), '1111100 icons', 'then Tools goes');
  B := ChatBarFit(34 + 70 + 34 + 76 + 34 + 5 * 8 - 1, 8, FULL, ICON);
  CheckEq(Shows(B), '1111000 icons', 'then Jobs');
  B := ChatBarFit(34 + 70 + 34 + 76 + 4 * 8 - 1, 8, FULL, ICON);
  CheckEq(Shows(B), '1110000 icons', 'then Undo and Redo');
  B := ChatBarFit(34 + 70 + 34 + 3 * 8 - 1, 8, FULL, ICON);
  CheckEq(Shows(B), '1100000 icons', 'then Files');
  B := ChatBarFit(10, 8, FULL, ICON);
  CheckEq(Shows(B), '1100000 icons', 'Parameters and Context stay whatever the width');
  CheckEq(ContextButtonText('90k ' + #$C2#$B7 + ' 113%', False, True), 'Context 90k ' + #$C2#$B7 + ' 113%',
    'Context in full');
  CheckEq(ContextButtonText('90k ' + #$C2#$B7 + ' 113%', True, True), '113%', 'its share alone');
  CheckEq(ContextButtonText('', False, True), 'Context', 'nothing counted yet');
  CheckEq(ContextButtonText('', True, True), '', 'and the sign alone');
  CheckEq(ContextButtonText('12k', True, True), '12k', 'one word: that word');

  { a button with no sign to show never gives up its words: icons off in
    the ini, or a style without the face }
  Check(IconFaceShown(True, True), 'icons on and the style has the face: a sign');
  Check(not IconFaceShown(False, True), '[ui] icon_buttons=false: no sign');
  Check(not IconFaceShown(True, False), 'the style lacks the face: no sign');
  Check(not IconFaceShown(False, False), 'neither: no sign');
  CheckEq(ParamsButtonText(False, True), 'Params', 'Parameters in words');
  CheckEq(ParamsButtonText(True, True), '', 'its sign alone');
  CheckEq(ParamsButtonText(True, False), 'Params', 'no sign to show: the word stays');
  CheckEq(ParamsButtonText(False, False), 'Params', 'in words, sign or none');
  CheckEq(ContextButtonText('', True, False), 'Ctx', 'no sign, nothing counted: a short word, not a blank');
  CheckEq(ContextButtonText('90k ' + #$C2#$B7 + ' 113%', True, False), 'Ctx 113%',
    'no sign: a short word before the share');
  CheckEq(ContextButtonText('90k ' + #$C2#$B7 + ' 113%', False, False),
    'Context 90k ' + #$C2#$B7 + ' 113%', 'in full it is the same with no sign');
  Check(ChatBarShortW(0, True, 40, 42, 24) = 40, 'a sign alone: the least width');
  Check(ChatBarShortW(30, True, 40, 42, 24) = 72, 'a sign and words: the words and the sign''s room');
  Check(ChatBarShortW(44, False, 40, 42, 24) = 68, 'words alone: the words and their padding');
  Check(ChatBarShortW(4, False, 40, 42, 24) = 40, 'never under the least width');
  Check(ChatBarShortW(15, False, 40, 42, 24) = 40, 'one px under it: the least width');
  Check(ChatBarShortW(-5, True, 40, 42, 24) = 40, 'nothing measured: the least width');
  Check(ChatBarShortW(1, True, 40, 42, 24) = 43, 'one px of words already takes the sign''s room');

  { a captioned button is never narrower than its words }
  Check(ButtonFitW(44, 79, 12) = 91, '"Connected" in a narrow window: its words, not the 44 that cut it to "Con"');
  Check(ButtonFitW(78, 79, 12) = 91, 'a compact window''s 78 is short of it too');
  Check(ButtonFitW(92, 79, 12) = 92, 'a place wide enough is kept');
  Check(ButtonFitW(92, 80, 12) = 92, 'to the last px');
  Check(ButtonFitW(92, 81, 12) = 93, 'and one px over grows it');
  Check(ButtonFitW(34, 0, 12) = 34, 'a sign alone has no words to fit: the padding is not added');
  Check(ButtonFitW(34, -3, 12) = 34, 'nothing measured: the place''s width');
  Check(ButtonFitW(8, 0, 12) = 8, 'even a place narrower than the padding: no words, nothing to fit');
  Check(ButtonFitW(58, 30, 42) = 72, 'a sign and words: the sign''s room is the padding');

  { the floating Details column stops above the composer }
  Check(DetailsFloatH(572, 140) = 432, 'floating: the tab less the composer, so Send is never under it');
  Check(DetailsFloatH(572, 0) = 572, 'nothing below: the whole tab');
  Check(DetailsFloatH(352, 112) = 240, 'a short window: what the composer leaves');
  Check(DetailsFloatH(100, 140) = 0, 'a composer taller than the tab: nothing, never negative');
  Check(DetailsFloatH(572, -8) = 572, 'no composer measured: the whole tab');
  Check(DetailsFloatH(-1, 140) = 0, 'no tab measured: nothing');

  { More's caret: from the tab's size alone }
  C := NavCaretPlace(84, 47, 8, 4, 8);
  Check((Abs(C.Left - 68) < 0.01) and (Abs(C.Top - 21.5) < 0.01), 'the caret: 8 in from the right, centred on the height');
  C := NavCaretPlace(84, 22, 8, 4, 8);
  Check(Abs(C.Top - 9) < 0.01, 'a tab not yet at the header''s height: centred on the height it has');
  C := NavCaretPlace(120, 47, 8, 4, 8);
  Check((Abs(C.Left - 104) < 0.01) and (Abs(C.Top - 21.5) < 0.01), 'a wider tab (a page''s name): the same inset, the same height');
  C := NavCaretPlace(10, 2, 8, 4, 8);
  Check((C.Left = 0) and (C.Top = 0), 'a tab smaller than the caret: at its corner, never outside');

  { the sessions column: what is saved and what is on screen }
  SS := SessionsStart(True);
  Check(SS.Pref and SS.Shown, 'starts as it was chosen');
  Check(not SessionsStart(False).Shown and not SessionsStart(False).Pref, 'or hidden, as chosen');
  { compact: Parameters opens, the drawer closes for it; the choice stays }
  SS := SessionsSet(SessionsStart(True), False, False, True);
  Check(SS.Pref and not SS.Shown, 'closed for another pane: not the person''s choice');
  SS := SessionsResized(SS, True, False);
  Check(SS.Pref and SS.Shown, 'widened: the column is back');
  { started compact, drawer closed by a pick, then widened }
  SS := SessionsResized(SessionsSet(SessionsStart(True), False, False, True), True, False);
  Check(SS.Shown, 'restart in a compact window, then widen: back too');
  { an explicit toggle in a compact window is for now }
  SS := SessionsSet(SessionsStart(True), False, True, True);
  Check(SS.Pref and not SS.Shown, 'toggled shut in compact: the wide choice stays');
  SS := SessionsSet(SessionsStart(False), True, True, True);
  Check(SS.Shown and not SS.Pref, 'toggled open in compact: shown, the wide choice stays');
  SS := SessionsResized(SS, True, False);
  Check(not SS.Shown, 'and widening goes back to the choice: hidden');
  { an explicit toggle in a wide window is the choice }
  SS := SessionsSet(SessionsStart(True), False, True, False);
  Check(not SS.Pref and not SS.Shown, 'hidden in a wide window: the choice, saved');
  Check(not SessionsStart(SS.Pref).Shown, 'and it survives a restart');
  SS := SessionsSet(SS, True, True, False);
  Check(SS.Pref and SS.Shown, 'shown again in a wide window: the choice');
  { shown for the moment in a wide window (the search shortcut) }
  SS := SessionsSet(SessionsStart(False), True, False, False);
  Check(SS.Shown and not SS.Pref, 'opened for the search: shown, not the choice');
  { narrowing, and resizes that do not leave compact, change nothing }
  SS := SessionsResized(SessionsStart(True), False, True);
  Check(SS.Shown, 'narrowing keeps the column, as a drawer');
  SS := SessionsResized(SessionsSet(SessionsStart(True), False, False, True), True, True);
  Check(not SS.Shown, 'still compact: the drawer stays shut');
  SS := SessionsResized(SessionsSet(SessionsStart(False), True, False, False), False, False);
  Check(SS.Shown, 'still wide: what is shown stays');
  { the column's saved width }
  Check(SessionsSaveW(400, 306, 306) = 400, 'cut down by a narrow window: the chosen width is saved');
  Check(SessionsSaveW(400, 306, 280) = 280, 'the splitter moved: that width');
  Check(SessionsSaveW(400, 306, 0) = 400, 'the column not on screen: the chosen width');
  Check(SessionsSaveW(280, 280, 280) = 280, 'nothing changed');

  { where the window opens }
  One[0] := Rect(0, 0, 1920, 1040);
  Two[0] := Rect(0, 0, 1920, 1040);
  Two[1] := Rect(1920, 0, 1280, 984);
  CheckEq(RectText(PlaceWindow(Rect(100, 80, 1200, 800), One, 480, 400)), '100,80 1200x800',
    'on screen: where it was left');
  CheckEq(RectText(PlaceWindow(Rect(1500, 600, 1200, 800), One, 480, 400)), '720,240 1200x800',
    'hanging off the right and bottom: moved back on');
  CheckEq(RectText(PlaceWindow(Rect(-300, -50, 1200, 800), One, 480, 400)), '0,0 1200x800',
    'off the left and top: moved back on');
  CheckEq(RectText(PlaceWindow(Rect(10, 10, 2600, 1500), One, 480, 400)), '0,0 1920x1040',
    'bigger than the screen: cut down to it');
  CheckEq(RectText(PlaceWindow(Rect(2000, 50, 1000, 700), Two, 480, 400)), '2000,50 1000x700',
    'on the second screen: left there');
  CheckEq(RectText(PlaceWindow(Rect(2000, 50, 1000, 700), One, 480, 400)), '920,50 1000x700',
    'that screen unplugged: onto the first');
  CheckEq(RectText(PlaceWindow(Rect(1700, 50, 1000, 700), Two, 480, 400)), '1920,50 1000x700',
    'across two screens: onto the one it is mostly on');
  CheckEq(RectText(PlaceWindow(Rect(2500, 500, 1300, 990), Two, 480, 400)), '1920,0 1280x984',
    'and cut down to that one''s size');
  CheckEq(RectText(PlaceWindow(Rect(50, 50, 200, 100), One, 480, 400)), '50,50 480x400',
    'never under the minimum');
  Saved := Rect(-5000, 7000, 900, 600);
  SetLength(None, 0);
  CheckEq(RectText(PlaceWindow(Saved, None, 480, 400)), '-5000,7000 900x600',
    'no screens known: left alone');
  R := PlaceWindow(Rect(0, 0, 900, 600), [Rect(0, 0, 400, 300)], 480, 400);
  CheckEq(RectText(R), '0,0 400x300', 'a screen smaller than the minimum: the screen''s size');

  { a short window }
  H := ShortPlan(800, 76, 34);
  Check(H.Intro and H.Footer and (H.ComposerH = 76), 'tall enough: nothing folds');
  H := ShortPlan(WIN_SHORT_H - 1, 76, 34);
  Check((not H.Intro) and (not H.Footer) and (H.ComposerH = 34),
    'short: the introductions and the footer go, the composer is one line');
  H := ShortPlan(WIN_SHORT_H, 76, 34);
  Check(H.Intro, 'the edge itself is not short');
end;

procedure TestAppPane;
begin
  WriteLn('chat''s App pane');
  CheckEq(AppProjectOfSession('', 'x'), '', 'no chat: no project');
  CheckEq(AppProjectOfSession('s1', ' mail '), 'mail', 'the linked project');
  CheckEq(AppProjectOfSession('desktop-packing-list', ''), 'packing-list', 'a desktop project conversation');
  CheckEq(AppProjectOfSession('desktop-packing-list', 'other'), 'other', 'a link wins');
  CheckEq(AppProjectOfSession('desktop-shell', ''), '', 'the desktop''s shell is no project');
  CheckEq(AppProjectOfSession('desktop-', ''), '', 'no slug');
  CheckEq(AppProjectOfSession('desktop-Bad', ''), '', 'capitals');
  CheckEq(AppProjectOfSession('desktop--x', ''), '', 'a leading dash');
  CheckEq(AppProjectOfSession('desktop-a--b', ''), '', 'a doubled dash');
  CheckEq(AppProjectOfSession('desktop-a-', ''), '', 'a trailing dash');
  CheckEq(AppProjectOfSession('desktop-' + StringOfChar('a', 65), ''), '', 'too long');
  CheckEq(AppProjectOfSession('chat-1', ''), '', 'an ordinary chat');
  CheckEq(AppProjectOfSession('session-mail', ''), '', 'another prefix of the same length');

  Check(AppsOriginOk('http://127.0.0.1:8081'), 'an apps origin');
  Check(AppsOriginOk('https://apps.example.com'), 'https');
  Check(not AppsOriginOk('http://x/apps'), 'a path');
  Check(not AppsOriginOk('http://'), 'no host');
  Check(not AppsOriginOk('javascript:x'), 'not http');
  Check(not AppsOriginOk(''), 'none');

  CheckEq(AppPageUrl('http://127.0.0.1:18790/', '', 'mail', '/apps/mail/'),
    'http://127.0.0.1:18790/apps/mail/', 'on the gateway, its slash once');
  CheckEq(AppPageUrl('http://g', 'http://a:8081', 'mail', '/apps/mail/~0123456789abcdef0123456789abcdef/'),
    'http://a:8081/apps/mail/~0123456789abcdef0123456789abcdef/', 'a keyed url on the apps origin');
  CheckEq(AppPageUrl('http://g', '', 'mail', 'http://evil/'), 'http://g/apps/mail/', 'a foreign url ignored');
  CheckEq(AppPageUrl('http://g', '', 'mail', '/apps/mail/~XYZ/'), 'http://g/apps/mail/', 'a bad key ignored');
  CheckEq(AppPageUrl('http://g', '', 'mail', '/apps/mail/~0123456789ABCDEF0123456789abcdef/'),
    'http://g/apps/mail/', 'a key in capitals ignored');
  CheckEq(AppPageUrl('http://g', '', 'mail', '/apps/mail/index.html'), 'http://g/apps/mail/', 'more than the app''s root ignored');
  CheckEq(AppPageUrl('http://g', '', 'mail', '/apps/m~x/'), 'http://g/apps/mail/', 'a ~ in the name ignored');
  CheckEq(AppPageUrl('http://g', 'http://a/x', 'mail', ''), 'http://g/apps/mail/', 'a bad apps origin: the gateway');

  Check(Pos('No app yet', AppStateNote(False, False, False, False, False, '', '')) = 1, 'none yet');
  CheckEq(AppStateNote(False, False, False, False, True, '', ''),
    'Building' + TEXT_ELLIPSIS + ' The app shows here as soon as the agent writes it.', 'none yet, a turn running');
  CheckEq(AppStateNote(True, True, True, False, True, 'html', ''), '', 'a turn running: the page still shows');
  CheckEq(AppStateNote(True, True, True, False, False, 'html', ''), '', 'a page that shows');
  CheckEq(AppStateNote(True, True, False, False, False, 'html', ''), 'The app has no entry page yet.', 'no entry page');
  Check(Pos('nothing to run yet', AppStateNote(True, False, True, False, False, 'python', '')) > 0, 'a program with no command');
  CheckEq(AppStateNote(True, False, True, True, False, 'python', 'running'), '', 'running');
  CheckEq(AppStateNote(True, False, True, True, False, 'python', 'building'), 'Building' + TEXT_ELLIPSIS, 'building');
  Check(Pos('failed to start', AppStateNote(True, False, True, True, False, 'python', 'failed')) > 0, 'failed');
  Check(Pos('has stopped', AppStateNote(True, False, True, True, False, 'fpc', 'exited')) > 0, 'exited');
  Check(Pos('a program (delphi)', AppStateNote(True, False, True, True, False, 'delphi', 'stopped')) > 0, 'stopped: what Run does');

  CheckEq(AppRunQuestion('Mail', ' python app.py '), 'Run the app Mail? It runs on the gateway''s machine:'#10#10'python app.py', 'with its command');
  CheckEq(AppRunQuestion('Mail', ''), 'Run the app Mail? It runs on the gateway''s machine.', 'no command known');
end;

procedure TestMarkdown;
begin
  WriteLn('a note as text');
  CheckEq(MarkdownReadingText(''), '', 'empty in, empty out');
  CheckEq(MarkdownReadingText('Just a line.'), 'Just a line.', 'plain text is unchanged');

  CheckEq(MarkdownReadingText('# 2026-12-02'#10#10'## Saved before compaction'#10'- one'#10'- two'),
    L(['2026-12-02', R(10, DRULE), '', 'Saved before compaction', R(23, RULE),
       BULLET + ' one', BULLET + ' two']),
    'headings underlined to their length, bullets as bullets');

  CheckEq(MarkdownReadingText('Intro'#10'### Deeper ###'#10'text'),
    L(['Intro', '', 'Deeper', 'text']),
    '### : a blank line before, no underline; the closing #s go');

  CheckEq(MarkdownReadingText('#hashtag is not a heading'), '#hashtag is not a heading',
    '#word (no space) is not a heading');

  CheckEq(MarkdownReadingText('- top'#10'  - nested'#10'    * deeper'#10'+ plus'),
    L([BULLET + ' top', '  ' + BULLET + ' nested', '    ' + BULLET + ' deeper', BULLET + ' plus']),
    'nested bullets: two spaces a level; -, * and + alike');

  CheckEq(MarkdownReadingText('- [ ] todo'#10'- [x] done'#10'- [X] Done'),
    L([BOX + ' todo', BOXDONE + ' done', BOXDONE + ' Done']), 'task boxes');

  CheckEq(MarkdownReadingText('1. first'#10'2) second'#10'  10. tenth'),
    L(['1. first', '2. second', '  10. tenth']), 'numbered items keep their number');

  CheckEq(MarkdownReadingText('> quoted **text**'#10'>'),
    L([BAR + ' quoted text', BAR]), 'a quote gets a bar; its markers go');

  CheckEq(MarkdownReadingText('above'#10'---'#10'below'),
    L(['above', '', R(24, RULE), '', 'below']), 'a rule');

  CheckEq(MarkdownReadingText('Run:'#10'```bash'#10'echo **not bold** `x`'#10'```'#10'after'),
    L(['Run:', '', '    echo **not bold** `x`', '', 'after']),
    'code is kept as written, indented, its fences gone');

  CheckEq(MarkdownReadingText('~~~'#10'  indented'#10'~~~'),
    '      indented', '~~~ fences too; the code''s own indent is kept');

  CheckEq(MarkdownReadingText('| a | b |'#10'|---|:-:|'#10'| 1 | 2 |'),
    L(['| a | b |', '| 1 | 2 |']), 'a table keeps its rows; the rule under the header goes');

  CheckEq(MarkdownReadingText('a'#10#10#10#10'b'#10#10), L(['a', '', 'b']),
    'blank runs become one; none at the end');

  CheckEq(MarkdownReadingText('a'#13#10'b'#13'c'), L(['a', 'b', 'c']), 'CRLF and CR line ends');

  WriteLn('inline markers');
  CheckEq(MarkdownReadingText('**bold**, *em*, ~~gone~~ and `code`'),
    'bold, em, gone and code', 'bold, em, struck and code lose their markers');
  CheckEq(MarkdownReadingText('`**kept**` and ``a`b``'), '**kept** and a`b',
    'nothing inside code changes; double-tick spans');
  CheckEq(MarkdownReadingText('see [the PR](https://example.com/pr/1 "title")'),
    'see the PR (https://example.com/pr/1)', 'a link: its text, then the address');
  CheckEq(MarkdownReadingText('[https://a.b](https://a.b) and <https://c.d>'),
    'https://a.b and https://c.d', 'a link whose text is its address, and an autolink');
  CheckEq(MarkdownReadingText('![diagram](img/d.png) here'), 'diagram here',
    'an image: its alt text');
  CheckEq(MarkdownReadingText('[[wiki]] and [a] (b)'), '[[wiki]] and [a] (b)',
    'brackets that are not a link stay');
  CheckEq(MarkdownReadingText('2 * 3 * 4, snake_case_name, a*b*c, a lone *'),
    '2 * 3 * 4, snake_case_name, a*b*c, a lone *', 'arithmetic and identifiers are left alone');
  CheckEq(MarkdownReadingText('x*y* z'), 'x*y* z',
    'a * inside a word does not open emphasis');
  CheckEq(MarkdownReadingText('\*not em\* and a\_b'), '*not em* and a_b', 'escapes: the character');
  CheckEq(MarkdownReadingText('**unclosed and `unclosed'), '**unclosed and `unclosed',
    'an unclosed marker stays');
  CheckEq(MarkdownReadingText('## **Bold** heading'),
    L(['Bold heading', R(12, RULE)]), 'a heading''s markers go before it is measured');
  CheckEq(MarkdownReadingText('# Café'),
    L(['Café', R(4, DRULE)]), 'the underline counts characters, not bytes');
end;

procedure TestToolParts;
var
  V: TToolPartView;
  Big, Many: string;
  i: Integer;
const
  Q = '"';
begin
  WriteLn('tool card parts');
  { a Pulado MCP result: the envelope, its text more JSON }
  V := ToolPartView('{"content":[{"type":"text","text":"{\"games\":[{\"id\":\"g_7f3a\",' +
    '\"name\":\"Knight Run\",\"cover\":\"http://h/covers/knight.png\",\"plays\":1284},' +
    '{\"id\":\"g_91c2\",\"name\":\"Cave Hop\",\"coverUrl\":\"https://cdn.x/c/91c2\",' +
    '\"published\":false}],\"total\":2,\"next\":null}"}]}', tpResult);
  CheckEq(V.Text, L(['games: 2 items',
    '  - id: g_7f3a', '    name: Knight Run', '    cover: http://h/covers/knight.png',
    '    plays: 1284',
    '  - id: g_91c2', '    name: Cave Hop', '    coverUrl: https://cdn.x/c/91c2',
    '    published: false',
    'total: 2', 'next: null']), 'an MCP result is unwrapped to its JSON, a list''s items after a dash');
  Check(V.Drawn, 'and is drawn, so Raw is offered');
  Check((Length(V.Images) = 2) and (V.Images[0] = 'http://h/covers/knight.png') and
    (V.Images[1] = 'https://cdn.x/c/91c2'), 'a result''s pictures: by extension, and by a key naming one');
  Check(Pos('\"games\"', V.Raw) > 0, 'Raw is the text as it came');

  V := ToolPartView('{"url":"http://h/covers/knight.png","cover":"https://cdn.x/c/1"}', tpArgs);
  Check(Length(V.Images) = 0, 'args name no pictures: the model wrote them');
  CheckEq(V.Text, L(['url: http://h/covers/knight.png', 'cover: https://cdn.x/c/1']), 'args drawn all the same');

  { a script: a block under its key, labelled with its language }
  V := ToolPartView('{"code":"$a = 1\nWrite-Output \"$($a) ok\"\n","lang":"powershell"}', tpArgs);
  CheckEq(V.Text, L(['code (powershell):', '  ' + BAR + ' $a = 1',
    '  ' + BAR + ' Write-Output "$($a) ok"']), 'a script is a block labelled with its lang, which is not repeated');
  V := ToolPartView('{"command":"ls -la","lang":"bash"}', tpArgs);
  CheckEq(V.Text, L(['command: ls -la', 'lang: bash']), 'a one-line command is a plain member, lang kept');

  { plain text: as it came, colours out, its picture URLs found }
  V := ToolPartView(#27'[32mok'#27'[0m saved https://h/a.png. and https://h/page.html', tpResult);
  CheckEq(V.Text, 'ok saved https://h/a.png. and https://h/page.html', 'plain text: ANSI colours out');
  Check(not V.Drawn, 'plain text is not drawn: no Raw');
  Check((Length(V.Images) = 1) and (V.Images[0] = 'https://h/a.png'),
    'a picture URL in text, the sentence''s full stop not part of it');
  V := ToolPartView('see https://h/a.png', tpArgs);
  Check(Length(V.Images) = 0, 'not in args');

  { an error is its text }
  V := ToolPartView('{"error":"refused","url":"https://h/x.png"}', tpError);
  CheckEq(V.Text, '{"error":"refused","url":"https://h/x.png"}', 'an error is its text');
  Check(not V.Drawn and (Length(V.Images) = 0), 'not drawn, no pictures');

  { MCP shapes }
  V := ToolPartView('{"content":[{"type":"text","text":"boom"}],"isError":true}', tpResult);
  CheckEq(V.Text, L(['isError: true', 'content: boom']), 'isError is kept');
  V := ToolPartView('{"content":[{"type":"image","data":"iVBORw0K","mimeType":"image/png"}]}', tpResult);
  CheckEq(V.Text, '(picture)', 'an MCP image is a picture');
  Check((Length(V.Images) = 1) and (V.Images[0] = 'data:image/png;base64,iVBORw0K'), 'as a data: URI');
  V := ToolPartView('{"content":[{"type":"text","text":"two"},{"type":"resource_link","uri":"file:///a.txt"}]}', tpResult);
  CheckEq(V.Text, L(['- two', '- file:///a.txt']), 'two parts, a link as its URI');
  V := ToolPartView('{"content":[{"type":"text","text":"x"}],"extra":1}', tpResult);
  CheckEq(V.Text, L(['content: 1 item', '  - type: text', '    text: x', 'extra: 1']),
    'an MCP lookalike with other keys is left as it is');
  V := ToolPartView('{"content":[{"type":"text","text":"plain words"}]}', tpResult);
  CheckEq(V.Text, 'plain words', 'an MCP text that is not JSON is that text');
  Check(V.Drawn, 'drawn: it is not what came');

  { lists, strings, numbers }
  V := ToolPartView('{"tags":["a","b",3,true],"empty":[],"none":{},"s":""}', tpArgs);
  CheckEq(V.Text, L(['tags: [a, b, 3, true]', 'empty: []', 'none: {}', 's: ""']),
    'a short list of plain values on one line; empties');
  V := ToolPartView('{"q":"{\"a\":1,\"b\":[{\"c\":2}]}"}', tpArgs);
  CheckEq(V.Text, L(['q:', '  a: 1', '  b: 1 item', '    - c: 2']), 'JSON inside a string is unwrapped in place');
  V := ToolPartView('[[1,2],[{"a":1}]]', tpResult);
  CheckEq(V.Text, L(['- [1, 2]', '- 1 item', '  - a: 1']), 'lists of lists');
  V := ToolPartView('{"s":"café 😀 \u00"}', tpArgs);
  Check(not V.Drawn, 'a bad \u escape: not JSON');
  V := ToolPartView('{"s":"café 😀"}', tpArgs);
  CheckEq(V.Text, 's: caf' + #$C3#$A9 + ' ' + #$F0#$9F#$98#$80, '\u escapes, a surrogate pair as one character');
  V := ToolPartView('{"a":}', tpResult);
  Check(not V.Drawn and (V.Text = '{"a":}'), 'broken JSON stays text');
  V := ToolPartView('{}', tpResult);
  Check(not V.Drawn, 'an empty object stays as it came');
  V := ToolPartView('{"a":1} trailing', tpResult);
  Check(not V.Drawn, 'JSON with text after it stays text');

  { limits }
  Many := '[';
  for i := 0 to 119 do
  begin
    if i > 0 then Many := Many + ',';
    Many := Many + '{"n":' + IntToStr(i) + '}';
  end;
  V := ToolPartView(Many + ']', tpResult);
  Check(Pos('- n: 99', V.Text) > 0, 'the first hundred items');
  Check(Pos('- n: 100', V.Text) = 0, 'not the hundred and first');
  Check(Pos(ELLIPSIS + ' 20 more (Raw has them all)', V.Text) > 0, 'the rest counted');
  V := ToolPartView('{"body":"' + StringOfChar('x', 5000) + '"}', tpArgs);
  Check(Pos(BAR + ' ' + StringOfChar('x', 4000) + sLineBreak, V.Text) > 0, 'a long string cut at 4,000');
  Check(Pos(ELLIPSIS + ' 1,000 more characters (Raw has them all)', V.Text) > 0, 'what was cut counted');
  Big := '{"a":"' + StringOfChar('y', TV_MAX_TREE) + '"}';
  V := ToolPartView(Big, tpResult);
  Check(not V.Drawn and (V.Text = Big), 'past TV_MAX_TREE: the text as it came');
  Many := '[';
  for i := 0 to 11 do
  begin
    if i > 0 then Many := Many + ',';
    Many := Many + Q + 'https://h/' + IntToStr(i mod 10) + '.png' + Q;
  end;
  V := ToolPartView('{"pics":' + Many + ']}', tpResult);
  Check(Length(V.Images) = TV_MAX_IMAGES, 'at most TV_MAX_IMAGES pictures, each once');

  Many := '';
  for i := 1 to 150 do Many := Many + '{"a":';
  Many := Many + '0';
  for i := 1 to 150 do Many := Many + '}';
  V := ToolPartView(Many, tpResult);
  Check(Pos(ELLIPSIS + ' nested deeper (Raw has it)', V.Text) > 0, 'nesting past TV_MAX_DEPTH is a note');
  Check(Pos(StringOfChar(' ', 2 * TV_MAX_DEPTH + 2) + 'a:', V.Text) = 0, 'and is not laid out');

  { data: pictures need no fetch: shown in args too }
  V := ToolPartView('{"image":"data:image/jpeg;base64,/9j/4AAQ","svg":"data:image/svg+xml;base64,PHN2Zz4="}', tpArgs);
  Check((Length(V.Images) = 1) and (V.Images[0] = 'data:image/jpeg;base64,/9j/4AAQ'),
    'a data:image string is a picture, in args too; SVG is not');
  Check(Pos('image: (picture)', V.Text) > 0, 'shown as (picture), not base64');

  { which URLs are pictures }
  Check(ToolImageUrl('https://x/a.PNG?v=2#f', ''), 'an extension, any case, before ? and #');
  Check(not ToolImageUrl('https://x/a.html', 'cover'), 'a page is no picture, whatever its key');
  Check(not ToolImageUrl('https://x/a.svg', ''), 'SVG: Studio cannot draw it');
  Check(ToolImageUrl('https://x/a', 'coverUrl'), 'coverUrl names a picture');
  Check(ToolImageUrl('https://x/a', 'image_url'), 'image_url too');
  Check(ToolImageUrl('https://x/a', 'thumbnails'), 'thumbnails too');
  Check(ToolImageUrl('https://x/a', 'art'), 'art, whole');
  Check(not ToolImageUrl('https://x/a', 'start'), 'start is not art');
  Check(not ToolImageUrl('https://x/a', 'part'), 'part is not art');
  Check(not ToolImageUrl('https://x/a', 'url'), 'url names nothing');
  Check(not ToolImageUrl('ftp://x/a.png', ''), 'http(s) only');
  Big := 'https://cdn.example/i/' + StringOfChar('k', 120) + '?sig=' + StringOfChar('s', 80);
  V := ToolPartView('{"coverUrl":"' + Big + '","images":[{"url":"' + Big + '2"}]}', tpResult);
  Check((Length(V.Images) = 2) and (V.Images[0] = Big) and (V.Images[1] = Big + '2'),
    'a URL past 160 characters is a picture by its key all the same');
  Check(Pos('coverUrl: ' + Big, V.Text) > 0, 'and one line, not a block');
  V := ToolPartView('{"images":[{"url":"https://x/1"},{"url":"https://x/2"}]}', tpResult);
  Check(Length(V.Images) = 2, 'images[].url: named by the list it is in');
  CheckEq(StripAnsiText(#27'[1;31mred'#27'[0m plain'), 'red plain', 'StripAnsiText');

  { the card's header }
  CheckEq(ToolCallHeader('execute_code', '{"code":"set -e\nfor g in a b; do\n  echo $g\ndone","lang":"bash"}'),
    'execute_code(lang=bash)', 'header: the script left out, its lang shown');
  CheckEq(ToolCallHeader('pulado__list_games', '{"limit": 10}'), 'pulado__list_games(limit=10)', 'header: key=value');
  CheckEq(ToolCallHeader('read_file', '{"path":"src/a.pas","offset":0,"all":true,"x":null}'),
    'read_file(path=src/a.pas, offset=0, all=true, x=null)', 'header: strings bare, numbers, literals');
  CheckEq(ToolCallHeader('write_file', '{"content":"line one\nline two"}'),
    'write_file(content=' + ELLIPSIS + ')', 'header: only a long value: its key and an ellipsis');
  CheckEq(ToolCallHeader('t', '{"tags":["a","b"],"opts":{"k":1},"e":[],"o":{}}'),
    't(tags=[a, b], e=[], o={})', 'header: a short list; an object left out');
  CheckEq(ToolCallHeader('t', '{}'), 't()', 'header: no args');
  CheckEq(ToolCallHeader('t', 'not  json'#10'at all'), 't(not json at all)', 'header: text on one line');
  Check(Length(ToolCallHeader('t', '{"a":"' + StringOfChar('x', 50) + '","b":"' + StringOfChar('y', 50) +
    '","c":"' + StringOfChar('z', 50) + '"}')) <= Length('t()') + 140 + 2, 'header: cut at 140');
end;


{ Setup: the guide's steps, what a profile clashes with in config.json,
  a setting as in effect. }
procedure TestSetup;
var
  FP, FV, PP, PV, C: TTextArray;
begin
  CheckEq(SetupStepCaption(SETUP_PROFILE), 'Step 2 of 7: Profile', 'a step''s caption');
  CheckEq(SetupStepName(SETUP_DONE), 'Done', 'the last step');
  CheckEq(SetupStepCaption(SETUP_VOICE), 'Step 5 of 7: Voice', 'the voice step, before Safety');
  Check(Pos('browser', SetupStepText(SETUP_VOICE)) > 0, 'the voice step says where it opens');
  Check(Pos('Stock', SetupStepText(SETUP_PROFILE)) > 0, 'the profile step names Stock');
  Check(Pos('recommended', SetupProfileText('stock', 'Stock TConfig.Create defaults')) > 0,
    'stock is the recommended one');
  CheckEq(SetupProfileText('low-token', 'Minimise tokens.'), 'low-token: Minimise tokens.', 'another profile');
  Check(Pos('Advanced', SetupProfileText('', '')) > 0, 'no profile points at Advanced');

  { config.json sets tool_output_cap and default_model its own way, and the
    providers list; the profile sets those and the router. Only the plain
    setting clashes. }
  FP := Txts(['tool_output_cap', 'default_model', 'providers', 'condense_reversible', 'auto_router.enabled']);
  FV := Txts(['1000', '"big"', '[{"name":"x"}]', 'true', 'false']);
  PP := Txts(['condense_reversible', 'tool_output_cap', 'default_model', 'providers', 'auto_router.enabled', 'gateway.token']);
  PV := Txts(['true', '8192', '"other"', '[{"name":"y"}]', 'true', '"t"']);
  C := SetupConflicts(PP, PV, FP, FV);
  CheckEq(IntToStr(Length(C)), '1', 'one clash');
  if Length(C) = 1 then CheckEq(C[0], 'tool_output_cap', 'the clash');
  { a later layer wins: the inherited value is replaced }
  PP := Txts(['tool_output_cap', 'tool_output_cap']);
  PV := Txts(['8192', '1000']);
  C := SetupConflicts(PP, PV, FP, FV);
  CheckEq(IntToStr(Length(C)), '0', 'the last layer''s value matches config.json');
  Check(Pos('tool_output_cap = 1000', SetupSetsText(PP, PV, FP, FV, C)) > 0, 'what it sets, once, last layer');
  CheckEq(SetupClashText('low-token', Txts(['tool_output_cap']), Txts(['8192']),
    Txts(['tool_output_cap']), Txts(['1000']), Txts(['tool_output_cap'])),
    'config.json sets 1 of these its own way, and config.json wins over a profile: ' +
    'tool_output_cap 1000 (low-token: 8192).', 'the clash in words');
  CheckEq(SetupClashText('stock', nil, nil, nil, nil, nil), '', 'no clash, no words');
  CheckEq(SetupSetsText(Txts(['a']), Txts(['1']), Txts(['a']), Txts(['2']), Txts(['a'])),
    'Sets 1: a = 1 (config.json: 2)', 'a clash shows config.json''s own value');

  { in effect: the file, else the profile, else the default }
  FP := Txts(['checkpoints_enabled']); FV := Txts(['false']);
  PP := Txts(['checkpoints_enabled', 'sandbox.restrict_to_workspace']); PV := Txts(['true', 'true']);
  CheckEq(SetupEffective('checkpoints_enabled', FP, FV, PP, PV, 'true'), 'false', 'config.json first');
  CheckEq(SetupEffective('sandbox.restrict_to_workspace', FP, FV, PP, PV, 'false'), 'true', 'then the profile');
  CheckEq(SetupEffective('heartbeat.enabled', FP, FV, PP, PV, 'false'), 'false', 'then the default');

  CheckEq(SetupJsonText('"debian:bookworm-slim"'), 'debian:bookworm-slim', 'a JSON string''s text');
  CheckEq(SetupJsonText('"a\"b"'), 'a"b', 'escapes');
  CheckEq(SetupJsonText('30'), '30', 'a number as written');
  CheckEq(SetupShowValue('true'), 'on', 'true reads on');
  CheckEq(SetupShowValue('"docker"'), 'docker', 'a string reads as its text');
  CheckEq(SETUP_SAFETY_PATHS[SETUP_SAFETY_COUNT - 1], 'heartbeat.interval_mins', 'the safety rows'' last path');

  Check(Pos('Nothing was changed', SetupDoneText(nil, True, False)) > 0, 'nothing done');
  Check(Pos('- Profile: low-token', SetupDoneText(Txts(['Profile: low-token']), True, True)) > 0, 'a line done');
  Check(Pos('recorded as done', SetupDoneText(nil, True, False)) > 0, 'recorded for every client');
  Check(Pos('recorded as done', SetupDoneText(nil, False, False)) = 0, 'not recorded: not said');
  Check(Pos('next starts', SetupDoneText(Txts(['x']), False, True)) > 0, 'the restart note');
end;

procedure TestThinkMode;
{ The thinking toggle: three states round and round, the web's words, the
  ini's word read back, and a thought's markdown read as text. }
var
  M: TThinkMode;
  Seen: string;
begin
  CheckEq(ThinkModeName(ThinkModeNext(tmHidden)), 'shown', 'hidden, then shown');
  CheckEq(ThinkModeName(ThinkModeNext(tmShown)), 'expanded', 'shown, then expanded');
  CheckEq(ThinkModeName(ThinkModeNext(tmExpanded)), 'hidden', 'expanded, then hidden');
  M := THINK_MODE_DEFAULT;
  Seen := '';
  repeat
    Seen := Seen + ThinkModeName(M) + ' ';
    M := ThinkModeNext(M);
  until M = THINK_MODE_DEFAULT;
  CheckEq(Seen, 'expanded hidden shown ', 'three clicks come back to where they started');
  CheckEq(ThinkModeName(THINK_MODE_DEFAULT), 'expanded', 'a Studio that never chose: expanded, as the web');
  for M := Low(TThinkMode) to High(TThinkMode) do
    Check(ThinkModeFromName(ThinkModeName(M)) = M, 'the ini word reads back: ' + ThinkModeName(M));
  Check(ThinkModeFromName(' Hidden ') = tmHidden, 'the ini word in any case');
  Check(ThinkModeFromName('') = THINK_MODE_DEFAULT, 'no word: the default');
  Check(ThinkModeFromName('1') = THINK_MODE_DEFAULT, 'a word it does not know: the default');
  CheckEq(ThinkModeHint(tmExpanded), 'Thinking: expanded ' + BG_SEND_DASH + ' click to hide',
    'the hint says the state, then what a click does');
  CheckEq(ThinkModeHint(tmHidden), 'Thinking: hidden ' + BG_SEND_DASH + ' click to show collapsed',
    'hidden: a click shows the cards closed');
  CheckEq(ThinkModeHint(tmShown), 'Thinking: collapsed ' + BG_SEND_DASH + ' click to expand',
    'shown: a click opens them');
  Check((ThinkModeLookup(tmHidden) <> ThinkModeLookup(tmShown)) and
    (ThinkModeLookup(tmShown) <> ThinkModeLookup(tmExpanded)) and
    (ThinkModeLookup(tmHidden) <> ThinkModeLookup(tmExpanded)), 'a sign for each state');
  Check((ThinkModeCaption(tmHidden) <> ThinkModeCaption(tmShown)) and
    (ThinkModeCaption(tmShown) <> ThinkModeCaption(tmExpanded)), 'words for each state');
  { the thought as the expanded card shows it: the reader the Memory tab's
    notes use, no markers left }
  Seen := MarkdownReadingText('### Plan'#10'- read **config** and `a.txt`'#10 +
    '- see [the docs](https://example.com/d)');
  Check(Pos('###', Seen) = 0, 'a thought''s heading loses its marks');
  Check(Pos('**', Seen) = 0, 'and its bold');
  Check(Pos('`', Seen) = 0, 'and its code marks');
  Check(Pos('the docs (https://example.com/d)', Seen) > 0, 'a link reads as its text and address');
end;

procedure TestMiniBar;
const
  CALL = #$E2#$8F#$BA;
  RES = #$E2#$8E#$BF;
var
  R: string;
  E: TMiniEdge;
  Sc: Boolean;
begin
  R := MiniReplyText('Looking.' + #10 + CALL + ' read_file(path=a-very-long-path/that/goes/on/and/on.txt)' +
    #10 + '  ' + RES + ' 120 lines' + #10#10 + 'Done.', 30);
  Check(Pos('Looking.', R) = 1, 'the reply text stays: ' + R);
  Check(Pos('> read_file(path=a-very', R) > 0, 'the call line is kept: ' + R);
  Check(Pos('on.txt', R) = 0, 'and cut to one short line: ' + R);
  Check(Pos(TEXT_ELLIPSIS, R) > 0, 'with an ellipsis where it was cut');
  Check(Pos(#10'    120 lines', R) > 0, 'the result line, indented: ' + R);
  Check(Pos(CALL, R) + Pos(RES, R) = 0, 'no marks a font may not have: ' + R);
  CheckEq(MiniReplyText(#10'  hi  '#10#10, 40), 'hi', 'blank ends dropped');
  CheckEq(MiniRunningTool('x' + #10 + CALL + ' shell(cmd=ls)'), 'shell', 'a call with no result: running');
  CheckEq(MiniRunningTool(CALL + ' shell(cmd=ls)' + #10 + '  ' + RES + ' ok'), '', 'a call with its result: not running');
  CheckEq(MiniRunningTool('plain text'), '', 'no trace: no tool');
  CheckEq(MiniStatusText(False, True, False, False, False, '', '', ''), 'disconnected', 'offline first');
  CheckEq(MiniStatusText(True, True, False, False, False, '', '', ''), 'thinking ' + TEXT_ELLIPSIS, 'nothing yet: thinking');
  CheckEq(MiniStatusText(True, True, False, False, False, '', '', CALL + ' web_fetch(url=x)'),
    'running web_fetch ' + TEXT_ELLIPSIS, 'a tool running');
  CheckEq(MiniStatusText(True, True, False, False, False, '', '', 'Hel'), 'replying ' + TEXT_ELLIPSIS, 'text coming');
  CheckEq(MiniStatusText(True, False, False, False, False, '', '', 'Hello'), 'connected', 'idle');
  CheckEq(MiniStatusText(True, True, False, False, False, '', 'read_file', 'Hel'),
    'running read_file ' + TEXT_ELLIPSIS, 'the tool the window knows is running');
  CheckEq(MiniStatusText(True, False, False, False, True, 'listen', '', ''), 'voice: listening', 'voice');
  Check(MiniSnapTop(15, 56, 0, 900, 24, 8, E) = 8, 'near the top: snapped');
  Check(E = meTop, 'to the top');
  Check(MiniSnapTop(830, 56, 0, 900, 24, 8, E) = 900 - 8 - 56, 'near the bottom: snapped');
  Check(E = meBottom, 'to the bottom');
  Check(MiniSnapTop(400, 56, 0, 900, 24, 8, E) = 400, 'the middle: left where it is');
  Check(E = meFree, 'free');
  Check(MiniClampAxis(-300, 640, 0, 1600) = 0, 'off the left: back on');
  Check(MiniClampAxis(1500, 640, 0, 1600) = 960, 'off the right: back on');
  Check(MiniClampAxis(100, 2000, 0, 1600) = 0, 'too wide: at the start');
  Check(MiniClampAxis(500, 640, 0, 1600) = 500, 'on screen: unchanged');
  { a reply put away stays away while it streams; the next one comes back }
  Check(MiniReplyStaysHidden(True, 'abc|3:4', 'abc|3:4'), 'the same reply, more text: still away');
  Check(not MiniReplyStaysHidden(True, 'abc|3:4', 'abc|3:6'), 'a new reply: back in view');
  Check(not MiniReplyStaysHidden(True, 'abc|3:4', 'abc|4:4'), 'a new chat: back in view');
  Check(not MiniReplyStaysHidden(True, 'abc|3:4', 'xyz|3:4'), 'another chat, the same place: back in view');
  Check(MiniReplyStaysHidden(True, '|3:4', 'xyz|3:4'), 'a new chat given its id while it streams: still away');
  Check(not MiniReplyStaysHidden(True, '|3:4', 'xyz|3:6'), 'and its next reply: back in view');
  Check(not MiniReplyStaysHidden(True, 'abc|3:4', '|3:4'), 'from a chat to a new one: back in view');
  Check(not MiniReplyStaysHidden(False, 'abc|3:4', 'abc|3:4'), 'not put away: shown');
  { the bar's width and what gives way: 30 grip + 10 + 6 paddings + Send
    and back at 40 = 126 fixed, 40 a button, the box at least 200 }
  Check(MiniBarWidth(1600, 640, 10, 300) = 640, 'a wide screen: the bar as wide as it wants');
  Check(MiniBarWidth(500, 640, 10, 300) = 480, 'a narrow one: what is left inside the insets');
  Check(MiniBarWidth(200, 640, 10, 300) = 300, 'never under the least');
  Check(MiniBarWidth(650, 640, 10, 300) = 630, 'just wider than the bar: the insets still count');
  Check(MiniBarWidth(660, 640, 10, 300) = 640, 'exactly the bar and its insets: all of it');
  Check(MiniBarParts(640, 126, 40, 200) = [mpAudio, mpComputer, mpVoice, mpDictate], '640: all four');
  Check(MiniBarParts(486, 126, 40, 200) = [mpAudio, mpComputer, mpVoice, mpDictate], 'the box exactly at its least: all four');
  Check(MiniBarParts(485, 126, 40, 200) = [mpComputer, mpVoice, mpDictate], 'a pixel less: reply audio goes first');
  Check(MiniBarParts(440, 126, 40, 200) = [mpVoice, mpDictate], 'then computer use');
  Check(MiniBarParts(400, 126, 40, 200) = [mpDictate], 'then Voice');
  Check(MiniBarParts(366, 126, 40, 200) = [mpDictate], 'Dictate stays while the box has its least');
  Check(MiniBarParts(360, 126, 40, 200) = [], 'and goes last');
  Check(MiniBarParts(100, 126, 40, 200) = [], 'no room at all: none, and no worse');
  { the box's width, and the lines a draft takes in it }
  Check(MiniBoxWidth(640, 126, 40, [mpAudio, mpComputer, mpVoice, mpDictate]) = 354, '640 with all four: 354 for the box');
  Check(MiniBoxWidth(460, 126, 40, [mpComputer, mpVoice, mpDictate]) = 214, '460 without reply audio: 214');
  Check(MiniBoxWidth(300, 126, 40, []) = 174, 'no buttons that give way: all but the fixed part');
  Check(MiniBoxWidth(100, 126, 40, [mpDictate]) = 0, 'never under nothing');
  Check((MiniMemoLines(17, 17, False, 4, Sc) = 1) and not Sc, 'one line of text: one line');
  Check((MiniMemoLines(51, 17, False, 4, Sc) = 3) and not Sc, 'the same draft wrapped to three: three');
  Check((MiniMemoLines(68, 17, False, 4, Sc) = 4) and not Sc, 'four: the most, and no scroll bar yet');
  Check((MiniMemoLines(85, 17, False, 4, Sc) = 4) and Sc, 'five: still four shown, with the scroll bar');
  Check((MiniMemoLines(51.6, 17.3, False, 4, Sc) = 3) and not Sc, 'a height a little off a whole line: the nearest');
  Check((MiniMemoLines(51, 17, True, 4, Sc) = 1) and not Sc, 'no text: one line whatever was measured');
  Check((MiniMemoLines(0, 17, False, 4, Sc) = 1) and not Sc, 'nothing measured: one line');
  Check((MiniMemoLines(51, 0, False, 4, Sc) = 1) and not Sc, 'no line height: one line, no division');
  { a menu 136 tall for a 36 px button, 4 px away }
  Check(MiniMenuTop(840, 36, 136, 4, 0, 900, False) = 700, 'docked at the bottom: over the button');
  Check(MiniMenuTop(20, 36, 136, 4, 0, 900, True) = 60, 'docked at the top: under it');
  Check(MiniMenuTop(20, 36, 136, 4, 0, 900, False) = 60, 'no room over it: under it');
  Check(MiniMenuTop(840, 36, 136, 4, 0, 900, True) = 700, 'no room under it: over it');
  Check(MiniMenuTop(140, 36, 136, 4, 0, 900, False) = 0, 'it just fits over: flush with the top');
  Check(MiniMenuTop(724, 36, 136, 4, 0, 900, True) = 764, 'it just fits under: flush with the bottom');
  Check(MiniMenuTop(60, 36, 136, 4, 0, 150, False) = 0, 'room on neither side: kept on the screen');
  Check(MiniMenuTop(60, 36, 136, 4, 0, 150, True) = 14, 'and under, as far down as the screen goes');
  Check(MiniMenuTop(400, 36, 136, 4, 0, 900, True) = 440, 'free, the upper half: under');
  Check(MiniMenuTop(400, 36, 136, 4, 0, 900, False) = 260, 'free, the lower half: over');
  Check(not MiniReplyStaysHidden(True, '|3:4', '3:4'), 'an id with no chat part is not the same reply');
  { notices: for 8 s, until the next action }
  Check(MiniNoticeShows('no microphone', 1000, 900, 1000), 'just came: shows');
  Check(MiniNoticeShows('no microphone', 1000, 1000, 8999), 'the action that caused it, same ms: shows');
  Check(not MiniNoticeShows('no microphone', 1000, 900, 1000 + MINI_NOTICE_MS), 'after 8 s: gone');
  Check(not MiniNoticeShows('no microphone', 1000, 1001, 1500), 'an action after it: gone');
  Check(not MiniNoticeShows('', 1000, 0, 1000), 'no notice: nothing');
  Check(not MiniNoticeShows('x', 2000, 0, 1000), 'a clock that went back: nothing');
  CheckEq(MiniNoticeLine('could not dictate: no microphone', 80), 'could not dictate: no microphone', 'short: as it is');
  CheckEq(MiniNoticeLine('abcdefghij', 4), 'abcd' + TEXT_ELLIPSIS, 'long: cut');
  CheckEq(MiniNoticeLine('first line'#10'second', 80), 'first line' + TEXT_ELLIPSIS, 'one line of it');
end;

procedure TestThinkStale;
begin
  Check(ThinkStaleAfter('PUT', '/v1/config', True), 'a saved config makes the level stale');
  Check(ThinkStaleAfter('put', '/V1/Config?live=1', True), 'in any case, with a query');
  Check(ThinkStaleAfter('POST', '/v1/config/reload', True), 'a part of the config too');
  Check(ThinkStaleAfter('POST', '/v1/profiles/use', True), 'a profile switch too');
  Check(not ThinkStaleAfter('PUT', '/v1/config', False), 'a failed save changed nothing');
  Check(not ThinkStaleAfter('GET', '/v1/config', True), 'a read changed nothing');
  Check(not ThinkStaleAfter('HEAD', '/v1/config', True), 'nor a HEAD');
  Check(not ThinkStaleAfter('', '/v1/config', True), 'no method, no change');
  Check(not ThinkStaleAfter('POST', '/v1/chat/completions', True), 'another endpoint is not the config');
  Check(not ThinkStaleAfter('PUT', '/v1/configuration', True), 'a name that only starts like it is not');
  Check(ThinkAnswerApplies(3, 3), 'the newest answer applies');
  Check(not ThinkAnswerApplies(2, 3), 'an older one does not');
  Check(not ThinkAnswerApplies(0, 1), 'nor one from before any');
end;

procedure TestThinkQuick;
var
  F: TThinkQuickFit;
  I: Integer;
  S: string;
begin
  { the value }
  CheckEq(ThinkLevelNorm(' High '), 'high', 'a level: lower case, trimmed');
  CheckEq(ThinkLevelNorm('default'), 'default', 'default is a level of its own here');
  CheckEq(ThinkLevelNorm('settings'), '', 'settings: no level of the chat''s own');
  CheckEq(ThinkLevelNorm('max'), '', 'not a level: none');
  CheckEq(ThinkLevelNorm(''), '', 'nothing: none');
  Check(ThinkLevelKnown('LOW') and ThinkLevelKnown('settings') and ThinkLevelKnown('inherit') and
    ThinkLevelKnown('auto'), '/think takes the levels and the words for Settings');
  Check(not ThinkLevelKnown('loud') and not ThinkLevelKnown(''), 'and nothing else');
  CheckEq(IntToStr(THINK_LEVEL_COUNT), '6', 'six choices');
  S := '';
  for I := 0 to High(THINK_LEVELS) do
  begin
    S := S + ThinkLevelTitle(THINK_LEVELS[I]) + '|';
    CheckEq(IntToStr(ThinkLevelIndex(THINK_LEVELS[I])), IntToStr(I), 'a level''s place: ' + THINK_LEVELS[I]);
    Check(ThinkLevelDesc(THINK_LEVELS[I], 'low') <> '', 'every line says something');
  end;
  CheckEq(S, 'As in Settings|Default|Off|Low|Medium|High|', 'the names, in the menu''s order');
  CheckEq(ThinkLevelDesc('', 'HIGH'), 'Settings says high; this chat follows it', 'the Settings line names the level');
  CheckEq(ThinkLevelDesc('', ''), 'Settings says default; this chat follows it', 'not known yet: default');
  { the level in force }
  CheckEq(ThinkLevelInForce('', 'medium'), 'medium', 'following Settings');
  CheckEq(ThinkLevelInForce('off', 'medium'), 'off', 'the chat''s own wins');
  CheckEq(ThinkLevelInForce('default', 'high'), 'default', 'also its own "default"');
  CheckEq(ThinkLevelInForce('', 'nonsense'), 'default', 'Settings unknown: default');
  { the button }
  CheckEq(ThinkQuickLabel('', 'medium', True), 'Medium', 'the label: the Settings level');
  CheckEq(ThinkQuickLabel('high', 'medium', True), 'High', 'the label: the chat''s');
  CheckEq(ThinkQuickLabel('high', 'medium', False), 'No thinking', 'the label: a model that takes none');
  CheckEq(ThinkQuickHint('', 'medium', 'gpt-5', True),
    'Thinking: medium, as in Settings. How hard the model thinks before and between tool calls; ' +
    'higher levels cost more tokens and time. /think changes it too.', 'the hint, following Settings');
  S := ThinkQuickHint('low', 'medium', 'gpt-5', True);
  Check(Pos('Thinking: low, for this chat. Settings says medium.', S) = 1, 'the hint, the chat''s own: ' + S);
  S := ThinkQuickHint('low', 'medium', 'gpt-4o', False);
  Check((Pos('gpt-4o', S) > 0) and (Pos('no thinking setting', S) > 0) and (Pos('Pick another model', S) > 0),
    'the hint for a model that takes none says why: ' + S);
  Check(Pos('this model', ThinkUnsupportedText('')) > 0, 'no model named: "this model"');
  { /think }
  CheckEq(ThinkLevelNext(''), 'off', 'the step from Settings');
  CheckEq(ThinkLevelNext('off'), 'low', 'off to low');
  CheckEq(ThinkLevelNext('low'), 'medium', 'low to medium');
  CheckEq(ThinkLevelNext('medium'), 'high', 'medium to high');
  CheckEq(ThinkLevelNext('high'), '', 'high back to Settings');
  CheckEq(ThinkLevelNext('default'), '', 'default back to Settings');
  CheckEq(ThinkParamsBit('High'), 'thinking high', 'the summary''s part');
  CheckEq(ThinkParamsBit(''), '', 'none when the chat follows Settings');
  CheckEq(ThinkSetText('low', 'high'), 'thinking: low for this chat', 'the status line, a level');
  CheckEq(ThinkSetText('', 'high'), 'thinking: as in Settings (high)', 'the status line, Settings');
  { the bar: the sign is 34 wide, the name adds 52, the gap is 8 }
  F := ThinkQuickFit(260, 40, 34, 52, 8);
  Check((F.Shape = tqLabel) and (F.ModelW = 260 - 94), 'a full model box: sign and name, taken from the model box');
  F := ThinkQuickFit(THINK_MODEL_KEEP + 94, 0, 34, 52, 8);
  Check((F.Shape = tqLabel) and (F.ModelW = THINK_MODEL_KEEP), 'exactly enough for the name');
  F := ThinkQuickFit(THINK_MODEL_KEEP + 93, 0, 34, 52, 8);
  Check((F.Shape = tqIcon) and (F.ModelW = THINK_MODEL_KEEP + 93 - 42), 'one short: the sign alone');
  F := ThinkQuickFit(260, 0, 34, 0, 8);
  Check((F.Shape = tqIcon) and (F.ModelW = 218), 'no name to show: the sign');
  F := ThinkQuickFit(THINK_MODEL_MIN + 42, 0, 34, 52, 8);
  Check((F.Shape = tqIcon) and (F.ModelW = THINK_MODEL_MIN), 'the model box at its least beside the sign');
  F := ThinkQuickFit(THINK_MODEL_MIN + 41, 0, 34, 52, 8);
  Check((F.Shape = tqIcon) and (F.ModelW = 0), 'no room for both: the sign in the model box''s place');
  F := ThinkQuickFit(0, 42, 34, 52, 8);
  Check((F.Shape = tqIcon) and (F.ModelW = 0), 'no model box, room in the bar: the sign');
  F := ThinkQuickFit(0, 41, 34, 52, 8);
  Check((F.Shape = tqHidden) and (F.ModelW = 0), 'no model box, no room: left out, never clipped');
  F := ThinkQuickFit(260, 40, 0, 52, 8);
  Check((F.Shape = tqHidden) and (F.ModelW = 260), 'no sign: nothing, the model box as it was');
  { whatever the shape, the pair never takes more than the model box had }
  for I := 0 to 400 do
  begin
    F := ThinkQuickFit(I, 0, 34, 52, 8);
    case F.Shape of
      tqLabel: Check((F.ModelW >= THINK_MODEL_KEEP) and (F.ModelW + 8 + 34 + 52 <= I), 'the name never overflows at ' + IntToStr(I));
      tqIcon: Check(((F.ModelW = 0) and (34 <= I)) or
        ((F.ModelW >= THINK_MODEL_MIN) and (F.ModelW + 8 + 34 <= I)), 'the sign never overflows at ' + IntToStr(I));
      tqHidden: Check(F.ModelW = I, 'left out: the model box keeps its width at ' + IntToStr(I));
    end;
  end;
end;

procedure TestModelGuess;
begin
  CheckEq(IntToStr(ModelSmallScore('gemini-3.5-flash-lite')), '2', 'flash-lite: two small names');
  CheckEq(IntToStr(ModelSmallScore('gemini-3.5-pro')), '0', '"gemini" is not "mini"');
  CheckEq(IntToStr(ModelSmallScore('MiniMax-M2')), '0', '"MiniMax" is not "mini"');
  CheckEq(IntToStr(ModelSmallScore('GPT-5-Mini')), '1', 'any case');
  CheckEq(IntToStr(ModelSmallScore('o4-mini')), '1', 'after a digit');
  CheckEq(GuessSmallModel(Txts(['gemini-3.5-pro', 'gemini-3.5-flash', 'gemini-3.5-flash-lite']),
    'gemini-3.5-flash'), 'gemini-3.5-flash-lite', 'Gemini, main flash');
  CheckEq(GuessSmallModel(Txts(['gemini-3.5-pro', 'gemini-3.5-flash', 'gemini-3.5-flash-lite']),
    'gemini-3.5-pro'), 'gemini-3.5-flash-lite', 'Gemini, main pro');
  CheckEq(GuessSmallModel(Txts(['claude-opus-5-5', 'claude-haiku-5-5', 'claude-sonnet-5-5']),
    'claude-opus-5-5'), 'claude-haiku-5-5', 'Anthropic: haiku');
  CheckEq(GuessSmallModel(Txts(['gpt-5', 'gpt-5-mini', 'gpt-5-nano']), 'gpt-5'),
    'gpt-5-mini', 'OpenAI: the first of the same size');
  CheckEq(GuessSmallModel(Txts(['MiniMax-M2', 'gpt-5', 'gpt-5-mini']), 'gpt-5'),
    'gpt-5-mini', 'not MiniMax for its "Mini"');
  CheckEq(GuessSmallModel(Txts(['big-a', 'big-b']), 'big-a'), 'big-b', 'no small name: the first other');
  CheckEq(GuessSmallModel(Txts(['only-model']), 'only-model'), '', 'a list of one: nothing else');
  CheckEq(GuessSmallModel(nil, ''), '', 'no list');
end;

begin
  TestNotes;
  TestFacts;
  TestSnippet;
  TestKb;
  TestFiles;
  TestSkills;
  TestCron;
  TestCheckpoints;
  TestStats;
  TestRelay;
  TestLogs;
  TestMcp;
  TestMcpDirectory;
  TestVault;
  TestWorkflow;
  TestSettings;
  TestBackground;
  TestContext;
  TestAppPane;
  TestFooterAndWindow;
  TestWindowSizes;
  TestMarkdown;
  TestToolParts;
  TestSetup;
  TestModelGuess;
  TestBgSendRefusal;
  TestThinkQuick;
  TestThinkStale;
  TestMiniBar;
  TestThinkMode;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('studio_text_tests: OK');
end.
