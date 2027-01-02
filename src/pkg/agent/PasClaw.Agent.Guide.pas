(*
  PasClaw.Agent.Guide -- guided runs: detectors, the finish gate and the
  fresh-context self-review the tool loop consults when config.json's
  "guide" block is on (PasClaw.Config.Guide has the types and the parser).

  A cheap model writes most of a change and then stops before it checks
  what the brief asked for. The guide does not change the model or the
  tools; it watches what the loop already sees and speaks only when a
  detector matches, so a rule that never fires costs no tokens.

  Detectors are small pure functions of one tool event (TGuideToolEvent)
  and what the turn did so far (TGuideFacts):

    truncated_write    a write or edit whose content looks cut off, or a
                       tool that said the write was truncated
    edit_mismatch      edit_file's old_text was not found: shows the lines
                       of the file closest to it
    shell_file_patch   sed -i / perl -pi / "> file" into a source file
                       through the shell instead of the edit tools
    tests_regressed    a test command that passed earlier in the turn fails
    green_unread_diff  tests pass after edits, but a changed file was not
                       read again since it was changed
    repeat_failure     the same failing command (or tool call) 3 times
    repeat_call        the same call with the same arguments 3 times with
                       no file changed in between, whatever it returned
    no_changes         the turn ends without changing a file although the
                       brief asks for a change
    tool_search_miss   tool_search found nothing: the everyday tools are
                       already loaded and are called directly

  The last three are for small local models, which loop on one call or
  stop and ask instead of writing the file.

  TGuideTurn holds one turn's state. The loop calls BeforeCall (a refuse
  rule can cancel the call), AfterResult (the notes to add to the result),
  OnFinish (finish rules and the gate: True = send the nudge back as a user
  message and go on) and, once the gate is satisfied, ReviewWanted /
  ReviewRequest / ReviewDone for the self-review: a new conversation with
  the same provider and model, given only the brief, the diff of the
  turn's changes and a fixed verdict format. A "fail" verdict becomes one
  bounded repair turn in the main conversation.

  Every way back to the model is counted and capped (rule max_fires, the
  gate's nudges, max_repairs), so a guided turn cannot loop.

  Process-wide totals for GET /v1/stats: GuideStatsAccumulate after each
  turn, GuideStatsJSON, GuideStatsReset.
*)
unit PasClaw.Agent.Guide;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Utils,          { TStringArray -- one spelling for both compilers }
  PasClaw.Providers.Types,
  PasClaw.Config.Guide;

(* Whether the guide runs on a turn with this provider kind (GetName) and
   model: off when not Enabled; with neither "auto" nor "models", every
   turn; otherwise when "auto" and the provider is local, or the model
   matches one of the "models" globs (case ignored). Why is for the log. *)
function GuideWantedFor(const G: TGuideConfig; const ProviderKind, Model: string;
                        out Why: string): Boolean;

type
  TGuidePhase = (gpCall, gpResult, gpFinish);
  TGuideCheckKind = (gckNone, gckTest, gckBuild);

  TGuideToolEvent = record
    Phase:      TGuidePhase;
    Name:       string;
    Args:       string;
    ResultText: string;
    Err:        string;
    Cancelled:  Boolean;
    CallNo:     Integer;
    Command:    string;    { shell_exec's command, '' otherwise }
    ExitCode:   Integer;   { shell_exec's exit=N; -1 when unknown }
    Path:       string;    { the file a file tool names, as given }
    FileText:   string;    { edit_mismatch: the file as it is now }
  end;

  TGuideFileFact = record
    Key:      string;    { resolved path }
    Display:  string;    { as the model named it }
    LastEdit: Integer;   { call number of the last landed change, 0 = none }
    LastRead: Integer;   { call number of the last read, 0 = none }
  end;

  TGuideRunFact = record
    Key:      string;    { NormalizeCommandKey, or 'tool:' + name + args }
    Display:  string;
    Check:    TGuideCheckKind;
    ExitCode: Integer;
    CallNo:   Integer;
  end;

  TGuideCallFact = record
    Key:    string;    { GuideCallKey }
    CallNo: Integer;
  end;

  TGuideFacts = record
    Files:     array of TGuideFileFact;
    Runs:      array of TGuideRunFact;
    Calls:     array of TGuideCallFact;   { every call that ran }
    Brief:     string;
    LastEdit:  Integer;
    EditCount: Integer;
  end;

  TGuideGateState = record
    Nudges:   Integer;
    ReqAsked: Boolean;
  end;

  TGuideVerdict = (gvPass, gvFail, gvUnknown);

  TGuideSnapshot = record
    Key, Display, Before: string;
    Existed: Boolean;
  end;

  TGuidePending = record
    CallId, Text: string;
  end;

  TGuideTurn = class
  private
    FCfg: TGuideConfig;
    FWorkspace: string;
    FBrief: string;
    FFacts: TGuideFacts;
    FGate: TGuideGateState;
    FStats: TGuideTurnStats;
    FSnaps: array of TGuideSnapshot;
    FPending: array of TGuidePending;
    FCallNo: Integer;
    FReviewForced: Boolean;
    FLastVerdict: TGuideVerdict;
    function KeyOf(const Path: string): string;
    procedure Snapshot(const Path: string);
    function Fire(const Rule: TGuideRule; const DetMsg: string): string;
    function EventFor(const Call: TToolCall; Phase: TGuidePhase): TGuideToolEvent;
  public
    constructor Create(const Cfg: TGuideConfig; const Workspace, Brief: string);
    { True = refuse the call; Refusal is its result. }
    function BeforeCall(const Call: TToolCall; out Refusal: string): Boolean;
    { The note to add to this call's result ('' = none). Landed: a
      successful call in a turn that can write (not plan mode). }
    function AfterResult(const Call: TToolCall; const ResultText, Err: string;
                         Cancelled, Landed: Boolean): string;
    { True = Nudge goes back to the model as a user message. }
    function OnFinish(out Nudge: string): Boolean;
    function ReviewWanted: Boolean;
    procedure ReviewRequest(out Msgs: TMessageArray; out SystemPrompt: string);
    { True = Repair goes back to the model as a user message. }
    function ReviewDone(StatusOk: Boolean; const Reply: string;
                        const Usage: TUsageInfo; out Repair: string): Boolean;
    function Diff: string;
    property Stats: TGuideTurnStats read FStats;
    property Facts: TGuideFacts read FFacts;
  end;

{ ---- pure helpers (exported for the tests) ---- }
function ShellExitCode(const ResultText: string): Integer;
function ClassifyCheckCommand(const Cmd: string): TGuideCheckKind;
function NormalizeCommandKey(const Cmd: string): string;
function ContentLooksTruncated(const Content, Path: string; out Reason: string): Boolean;
function ClosestMatchSnippet(const FileText, OldText: string): string;
function ShellPatchTarget(const Cmd: string; out Kind, Target: string): Boolean;
function IsFileWriteTool(const Name: string): Boolean;
function IsFileReadTool(const Name: string): Boolean;
function ToolTargetPaths(const Name, ArgsJSON: string): TStringArray;
function JsonArgStr(const ArgsJSON, Key: string): string;
function ExtractBrief(const Messages: array of TMessage): string;
(* 'sh:' + the normalized command for shell_exec, else
   'tool:' + name + ':' + args. *)
function GuideCallKey(const Name, Args, Command: string): string;
{ Whether the brief asks for a change (a verb such as "implement" or
  "fix", or a source file named); Files gets the source files it names. }
function BriefAsksForChange(const Brief: string; out Files: string): Boolean;
function SimpleFileDiff(const Display, Before, After: string;
                        BeforeExisted, AfterExists: Boolean): string;

{ ---- detectors ---- }
function DetectTruncatedWrite(const Ev: TGuideToolEvent; out Msg: string): Boolean;
function DetectEditMismatch(const Ev: TGuideToolEvent; out Msg: string): Boolean;
function DetectShellFilePatch(const Ev: TGuideToolEvent; out Msg: string): Boolean;
function DetectTestsRegressed(const Ev: TGuideToolEvent; const F: TGuideFacts; out Msg: string): Boolean;
function DetectGreenUnreadDiff(const Ev: TGuideToolEvent; const F: TGuideFacts; out Msg: string): Boolean;
function DetectRepeatFailure(const Ev: TGuideToolEvent; const F: TGuideFacts; out Msg: string): Boolean;
function DetectRepeatCall(const Ev: TGuideToolEvent; const F: TGuideFacts; out Msg: string): Boolean;
function DetectNoChanges(const Ev: TGuideToolEvent; const F: TGuideFacts; out Msg: string): Boolean;
function DetectToolSearchMiss(const Ev: TGuideToolEvent; out Msg: string): Boolean;
function RunDetector(D: TGuideDetector; const Ev: TGuideToolEvent; const F: TGuideFacts;
                     out Msg: string): Boolean;
(* Fold one event into the facts. Edits count only when Landed. Reads are
   the file-read tools; runs are shell commands and failed tool calls. *)
procedure NoteGuideEvent(var F: TGuideFacts; const Ev: TGuideToolEvent;
                         const Keys, Displays: TStringArray; Landed: Boolean);

{ ---- the finish gate ---- }
function EvidenceAfterLastEdit(const F: TGuideFacts): Boolean;
function ChangedFilesList(const F: TGuideFacts; Max: Integer): string;
function GateCheck(const G: TGuideConfig; const F: TGuideFacts;
                   var S: TGuideGateState; out Msg: string): Boolean;

{ ---- the self-review ---- }
function ReviewSystemPrompt: string;
function ReviewUserMessage(const Brief, Diff: string): string;
function ParseVerdict(const Reply: string; out Issues: string): TGuideVerdict;
function RepairMessage(const Issues: string): string;

{ ---- process-wide totals for /v1/stats ---- }
procedure GuideStatsAccumulate(const S: TGuideTurnStats);
function GuideStatsJSON: string;
procedure GuideStatsReset;

(* ---- the per-model turn log, for `pasclaw maintain` ----

   One JSON line per guided turn in <workspace>/guide/turns.jsonl: when,
   the provider and model, and what the guide did. Maintenance reads it
   back per model, says where the guide acts and where it never does
   (on a strong model every review passes and no rule fires: it only
   costs the review's tokens), and drops lines past its window. *)
type
  TGuideModelUsage = record
    Provider, Model: string;
    Turns:        Integer;
    ActedTurns:   Integer;   { a rule fired, the gate nudged, or the review failed }
    Fires:        Integer;
    GateNudges:   Integer;
    ReviewRuns:   Integer;
    ReviewFails:  Integer;
    ReviewTokens: Int64;     { input + output }
  end;
  TGuideModelUsageArray = array of TGuideModelUsage;

const
  { a model needs this many guided turns before maintenance judges it }
  GuideIdleMinTurns = 10;

function GuideTurnLogPath(const WsDir: string): string;
{ Append this turn (S.Active only). Errors are logged, never raised. }
procedure GuideLogTurn(const Path: string; NowUnix: Int64;
                       const Provider, Model: string; const S: TGuideTurnStats);
{ The turns at or after SinceUnix, per provider + model, most turns first. }
function GuideUsageByModel(const Path: string; SinceUnix: Int64): TGuideModelUsageArray;
{ Rewrite the log without lines before SinceUnix; the number dropped. }
function GuideLogTrim(const Path: string; SinceUnix: Int64): Integer;
(* One report line for a model; Idle says the guide never acted in
   GuideIdleMinTurns or more turns (then the line says how to stop it). *)
function GuideUsageLine(const U: TGuideModelUsage; out Idle: Boolean): string;

const
  GuideNotePrefix = '[guide] ';
  GuideReviewMarker = 'VERDICT: pass';
  GuideMaxDiffChars = 24000;
  GuideMaxBriefChars = 12000;

implementation

uses
  SyncObjs,
  PasClaw.JSON,
  PasClaw.Logger,
  PasClaw.Hashline,
  PasClaw.Tools.Sandbox,
  PasClaw.Permissions,          { GlobMatch }
  PasClaw.Providers.Catalog;    { IsLocalProviderKind }

function GuideWantedFor(const G: TGuideConfig; const ProviderKind, Model: string;
                        out Why: string): Boolean;
var
  i: Integer;
begin
  Why := '';
  Result := False;
  if not G.Enabled then begin Why := 'off'; Exit; end;
  if (not G.Auto) and (Length(G.Models) = 0) then begin Why := 'on'; Exit(True); end;
  for i := 0 to High(G.Models) do
    if GlobMatch(G.Models[i], Model) then   { case ignored }
    begin
      Why := Format('model "%s" matches "%s"', [Model, G.Models[i]]);
      Exit(True);
    end;
  if G.Auto and IsLocalProviderKind(ProviderKind) then
  begin
    Why := Format('"auto": %s is a local provider', [ProviderKind]);
    Exit(True);
  end;
  if G.Auto then
    Why := Format('"auto": %s is not a local provider', [ProviderKind])
  else
    Why := '';
  if Length(G.Models) > 0 then
  begin
    if Why <> '' then Why := Why + ', and ';
    Why := Why + Format('model "%s" matches no "models" entry', [Model]);
  end;
end;


{ ==================================================================== }
{ small string helpers                                                 }
{ ==================================================================== }

function JsonArgStr(const ArgsJSON, Key: string): string;
var
  O: TJsonObject;
begin
  Result := '';
  if Trim(ArgsJSON) = '' then Exit;
  try
    O := TJsonObject.Parse(ArgsJSON);
  except
    O := nil;
  end;
  if O = nil then Exit;
  try
    Result := O.GetStr(Key, '');
  finally
    O.Free;
  end;
end;

function SplitLinesOf(const S: string): TStringList;
begin
  Result := TStringList.Create;
  Result.Text := StringReplace(S, #13#10, #10, [rfReplaceAll]);
end;

function OneLine(const S: string; MaxLen: Integer): string;
begin
  Result := StringReplace(S, #13, ' ', [rfReplaceAll]);
  Result := StringReplace(Result, #10, ' ', [rfReplaceAll]);
  Result := Trim(Result);
  if Length(Result) > MaxLen then Result := Utf8SafeTruncate(Result, MaxLen) + '...';
end;

function EndsWithText(const S, Suffix: string): Boolean;
begin
  Result := (Length(S) >= Length(Suffix)) and
            SameText(Copy(S, Length(S) - Length(Suffix) + 1, MaxInt), Suffix);
end;

function LowerExt(const Path: string): string;
begin
  Result := LowerCase(ExtractFileExt(Path));
end;

function IsSourceExt(const Ext: string): Boolean;
const
  Src: array[0..33] of string = ('.py', '.js', '.ts', '.jsx', '.tsx', '.mjs', '.cjs',
    '.c', '.h', '.cpp', '.hpp', '.cc', '.java', '.go', '.rs', '.cs', '.php', '.rb',
    '.swift', '.kt', '.pas', '.pp', '.dpr', '.inc', '.lpr', '.sh', '.html', '.css',
    '.scss', '.vue', '.lua', '.pl', '.m', '.scala');
var
  i: Integer;
begin
  Result := False;
  for i := 0 to High(Src) do
    if Ext = Src[i] then Exit(True);
end;

{ ==================================================================== }
{ tool classification                                                  }
{ ==================================================================== }

function IsFileWriteTool(const Name: string): Boolean;
begin
  Result := (Name = 'write_file') or (Name = 'append_file') or (Name = 'fs_write') or
            (Name = 'edit_file') or (Name = 'fs_edit_hashline') or (Name = 'apply_patch');
end;

function IsFileReadTool(const Name: string): Boolean;
begin
  Result := (Name = 'read_file') or (Name = 'fs_read');
end;

function PatchFirstPath(const Patch: string): string;
var
  Line: string;
  P: Integer;
begin
  Line := Patch;
  P := Pos(#10, Line);
  if P > 0 then Line := Copy(Line, 1, P - 1);
  Line := Trim(StringReplace(Line, #13, '', [rfReplaceAll]));
  if Copy(Line, 1, Length(HL_FILE_PREFIX)) = HL_FILE_PREFIX then
    Line := Copy(Line, Length(HL_FILE_PREFIX) + 1, MaxInt);
  P := Pos(HL_FILE_HASH_SEP, Line);
  if P > 0 then Line := Copy(Line, 1, P - 1);
  Result := Trim(Line);
end;

(* Every file a hashline patch names: each section starts with a line
   "<prefix>path#hash" (Codex review on #828: a patch-only edit_file call
   names its files this way, and the guide missed them). *)
procedure AddUnique(var A: TStringArray; const S: string); forward;

procedure AddPatchPaths(var A: TStringArray; const Patch: string);
var
  L: TStringList;
  i: Integer;
begin
  L := SplitLinesOf(Patch);
  try
    for i := 0 to L.Count - 1 do
      if Copy(L[i], 1, Length(HL_FILE_PREFIX)) = HL_FILE_PREFIX then
        AddUnique(A, PatchFirstPath(L[i]));
  finally
    L.Free;
  end;
end;

procedure AddUnique(var A: TStringArray; const S: string);
var
  i: Integer;
begin
  if Trim(S) = '' then Exit;
  for i := 0 to High(A) do
    if A[i] = S then Exit;
  SetLength(A, Length(A) + 1);
  A[High(A)] := S;
end;

function ToolTargetPaths(const Name, ArgsJSON: string): TStringArray;
var
  L: TStringList;
  i: Integer;
  Line, Patch: string;

  procedure TryPrefix(const Pref: string);
  begin
    if Copy(Line, 1, Length(Pref)) = Pref then
      AddUnique(Result, Trim(Copy(Line, Length(Pref) + 1, MaxInt)));
  end;

begin
  SetLength(Result, 0);
  if (Name = 'write_file') or (Name = 'append_file') or (Name = 'fs_write') or
     IsFileReadTool(Name) then
    AddUnique(Result, JsonArgStr(ArgsJSON, 'path'))
  else if (Name = 'edit_file') or (Name = 'fs_edit_hashline') then
  begin
    AddUnique(Result, JsonArgStr(ArgsJSON, 'path'));
    if Length(Result) = 0 then
      AddPatchPaths(Result, JsonArgStr(ArgsJSON, 'patch'));
  end
  else if Name = 'apply_patch' then
  begin
    Patch := JsonArgStr(ArgsJSON, 'patch');
    L := SplitLinesOf(Patch);
    try
      for i := 0 to L.Count - 1 do
      begin
        Line := L[i];
        TryPrefix('*** Add File: ');
        TryPrefix('*** Update File: ');
        TryPrefix('*** Delete File: ');
        TryPrefix('*** Move to: ');
      end;
    finally
      L.Free;
    end;
  end;
end;

function ShellExitCode(const ResultText: string): Integer;
var
  Line: string;
  P: Integer;
begin
  Result := -1;
  Line := ResultText;
  P := Pos(#10, Line);
  if P > 0 then Line := Copy(Line, 1, P - 1);
  Line := Trim(Line);
  if Copy(Line, 1, 5) <> 'exit=' then Exit;
  Result := StrToIntDef(Trim(Copy(Line, 6, MaxInt)), -1);
end;

{ Split a command line into words, quote-aware ('...' and "..."); the
  operators && || ; | > >> < are words of their own. }
function ShellWords(const Cmd: string): TStringArray;
var
  i, N: Integer;
  Cur: string;
  Q: Char;
  C: Char;

  procedure Push;
  begin
    if Cur <> '' then
    begin
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Cur;
      Cur := '';
    end;
  end;

  procedure PushOp(const Op: string);
  begin
    Push;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Op;
  end;

begin
  SetLength(Result, 0);
  Cur := '';
  Q := #0;
  N := Length(Cmd);
  i := 1;
  while i <= N do
  begin
    C := Cmd[i];
    if Q <> #0 then
    begin
      if C = Q then Q := #0
      else if (C = '\') and (Q = '"') and (i < N) then
      begin
        Inc(i);
        Cur := Cur + Cmd[i];
      end
      else Cur := Cur + C;
      Inc(i);
      Continue;
    end;
    case C of
      '''', '"': begin Q := C; Inc(i); Continue; end;
      ' ', #9, #10, #13: Push;
      ';': PushOp(';');
      '&':
        if (Cur <> '') and (Cur[Length(Cur)] = '>') then Cur := Cur + C   { 2>&1 }
        else if (i < N) and (Cmd[i + 1] = '&') then begin PushOp('&&'); Inc(i); end
        else if (i < N) and (Cmd[i + 1] = '>') then begin Cur := Cur + '&>'; Inc(i); end
        else PushOp('&');
      '|':
        if (i < N) and (Cmd[i + 1] = '|') then begin PushOp('||'); Inc(i); end
        else PushOp('|');
      '>':
        if (Cur <> '') and CharInSet(Cur[Length(Cur)], ['0'..'9', '&']) then
          { 2>file, 2>&1, &>file: not stdout into a file }
          Cur := Cur + C
        else if (i < N) and (Cmd[i + 1] = '>') then begin PushOp('>>'); Inc(i); end
        else PushOp('>');
      '<':
        if (i < N) and (Cmd[i + 1] = '<') then
        begin
          PushOp('<<');
          Inc(i);
        end
        else PushOp('<');
    else
      Cur := Cur + C;
    end;
    Inc(i);
  end;
  Push;
end;

function IsOpWord(const W: string): Boolean;
begin
  Result := (W = '&&') or (W = '||') or (W = ';') or (W = '|') or (W = '&');
end;

function BaseWord(const W: string): string;
begin
  Result := LowerCase(ExtractFileName(StringReplace(W, '\', '/', [rfReplaceAll])));
  if Pos('/', W) > 0 then
    Result := LowerCase(Copy(W, LastDelimiter('/', W) + 1, MaxInt));
end;

function ClassifySegment(const W: TStringArray; First, Last: Integer): TGuideCheckKind;
var
  i, j: Integer;
  Cmd, Rest, A: string;

  function HasWord(const S: string): Boolean;
  var
    k: Integer;
  begin
    Result := False;
    for k := j + 1 to Last do
      if LowerCase(W[k]) = S then Exit(True);
  end;

  function AnyArgContains(const S: string): Boolean;
  var
    k: Integer;
  begin
    Result := False;
    for k := j + 1 to Last do
      if Pos(S, LowerCase(W[k])) > 0 then Exit(True);
  end;

begin
  Result := gckNone;
  j := First;
  { skip VAR=value prefixes and "env" / "timeout N" / "time" wrappers }
  while j <= Last do
  begin
    A := W[j];
    if (Pos('=', A) > 1) and (Pos('-', A) <> 1) then begin Inc(j); Continue; end;
    Cmd := BaseWord(A);
    if (Cmd = 'env') or (Cmd = 'time') or (Cmd = 'nice') then begin Inc(j); Continue; end;
    if (Cmd = 'timeout') and (j < Last) then begin Inc(j, 2); Continue; end;
    Break;
  end;
  if j > Last then Exit;
  Cmd := BaseWord(W[j]);
  Rest := '';
  for i := j + 1 to Last do Rest := Rest + ' ' + LowerCase(W[i]);

  if (Cmd = 'pytest') or (Cmd = 'py.test') or (Cmd = 'jest') or (Cmd = 'mocha') or
     (Cmd = 'vitest') or (Cmd = 'tox') or (Cmd = 'phpunit') or (Cmd = 'rspec') or
     (Cmd = 'ctest') or (Cmd = 'nosetests') or (Cmd = 'ava') or (Cmd = 'tap') then
    Exit(gckTest);
  if (Cmd = 'python') or (Cmd = 'python3') or (Cmd = 'py') or (Cmd = 'pypy3') then
  begin
    if (Pos('-m pytest', Rest) > 0) or (Pos('-m unittest', Rest) > 0) or
       (Pos('-m nose', Rest) > 0) then Exit(gckTest);
    if (Pos('-m py_compile', Rest) > 0) or (Pos('-m compileall', Rest) > 0) then Exit(gckBuild);
    if (j < Last) and (Pos('test', BaseWord(W[j + 1])) > 0) then Exit(gckTest);
    Exit;
  end;
  if (Cmd = 'npm') or (Cmd = 'yarn') or (Cmd = 'pnpm') or (Cmd = 'bun') then
  begin
    if HasWord('test') or HasWord('t') or AnyArgContains('test') then Exit(gckTest);
    if HasWord('build') or AnyArgContains('build') or AnyArgContains('tsc') then Exit(gckBuild);
    Exit;
  end;
  if Cmd = 'node' then
  begin
    if HasWord('--test') then Exit(gckTest);
    if HasWord('--check') or HasWord('-c') then Exit(gckBuild);
    if (j < Last) and (Pos('test', BaseWord(W[j + 1])) > 0) then Exit(gckTest);
    Exit;
  end;
  if (Cmd = 'go') or (Cmd = 'cargo') or (Cmd = 'dotnet') or (Cmd = 'swift') then
  begin
    if HasWord('test') then Exit(gckTest);
    if HasWord('build') or HasWord('check') or HasWord('vet') then Exit(gckBuild);
    Exit;
  end;
  if (Cmd = 'make') or (Cmd = 'gmake') or (Cmd = 'ninja') then
  begin
    if AnyArgContains('test') or HasWord('check') then Exit(gckTest);
    Exit(gckBuild);
  end;
  if (Cmd = 'gcc') or (Cmd = 'g++') or (Cmd = 'clang') or (Cmd = 'clang++') or
     (Cmd = 'cc') or (Cmd = 'fpc') or (Cmd = 'tsc') or (Cmd = 'javac') or
     (Cmd = 'mvn') or (Cmd = 'gradle') or (Cmd = 'lazbuild') or (Cmd = 'msbuild') or
     (Cmd = 'dcc32') or (Cmd = 'dcc64') or (Cmd = 'rustc') or (Cmd = 'cmake') then
  begin
    if (Cmd = 'mvn') or (Cmd = 'gradle') then
      if HasWord('test') or HasWord('check') then Exit(gckTest);
    Exit(gckBuild);
  end;
  if (Cmd = 'sh') or (Cmd = 'bash') or (Cmd = 'zsh') then
  begin
    if (j < Last) and (Pos('test', BaseWord(W[j + 1])) > 0) then Exit(gckTest);
    Exit;
  end;
  { ./run_tests.sh, ./test.sh, tests/run }
  if ((Pos('./', W[j]) = 1) or (Pos('/', W[j]) > 0)) and (Pos('test', Cmd) > 0) then
    Exit(gckTest);
end;

function ClassifyCheckCommand(const Cmd: string): TGuideCheckKind;
var
  W: TStringArray;
  i, Start: Integer;
  K: TGuideCheckKind;
begin
  Result := gckNone;
  W := ShellWords(Cmd);
  Start := 0;
  for i := 0 to Length(W) do
    if (i = Length(W)) or IsOpWord(W[i]) then
    begin
      if i > Start then
      begin
        K := ClassifySegment(W, Start, i - 1);
        if K = gckTest then Exit(gckTest);
        if K = gckBuild then Result := gckBuild;
      end;
      { what a pipe feeds (| tail, | grep) is not a check of its own }
      Start := i + 1;
    end;
end;

function NormalizeCommandKey(const Cmd: string): string;
var
  W: TStringArray;
  i: Integer;
  L: string;
  SkipPipe: Boolean;
begin
  W := ShellWords(Cmd);
  Result := '';
  SkipPipe := False;
  i := 0;
  { a leading "cd dir &&" names where, not what }
  if (Length(W) >= 3) and (LowerCase(W[0]) = 'cd') and (W[2] = '&&') then i := 3;
  while i <= High(W) do
  begin
    L := LowerCase(W[i]);
    if L = '|' then
    begin
      { "| tail -n 20", "| head", "| grep x": display only }
      SkipPipe := True;
      Inc(i);
      Continue;
    end;
    if IsOpWord(L) then SkipPipe := False;
    if SkipPipe then begin Inc(i); Continue; end;
    if (L = '2>&1') or (L = '-q') or (L = '-v') or (L = '-vv') or (L = '-x') or
       (L = '-s') or (L = '--quiet') or (L = '--verbose') or (Pos('--tb=', L) = 1) or
       (L = '-rA') then
    begin
      Inc(i);
      Continue;
    end;
    if Result <> '' then Result := Result + ' ';
    Result := Result + L;
    Inc(i);
  end;
end;

{ ==================================================================== }
{ truncated_write                                                       }
{ ==================================================================== }

type
  TLangKind = (lkNone, lkPy, lkC, lkPas, lkShell);

function LangOf(const Path: string): TLangKind;
var
  E: string;
begin
  E := LowerExt(Path);
  if (E = '.py') or (E = '.rb') then Exit(lkPy);
  if (E = '.sh') then Exit(lkShell);
  if (E = '.pas') or (E = '.pp') or (E = '.dpr') or (E = '.inc') or (E = '.lpr') then Exit(lkPas);
  if (E = '.js') or (E = '.ts') or (E = '.jsx') or (E = '.tsx') or (E = '.mjs') or
     (E = '.cjs') or (E = '.c') or (E = '.h') or (E = '.cpp') or (E = '.hpp') or
     (E = '.cc') or (E = '.java') or (E = '.go') or (E = '.rs') or (E = '.cs') or
     (E = '.php') or (E = '.swift') or (E = '.kt') or (E = '.json') or (E = '.css') or
     (E = '.scss') or (E = '.scala') then Exit(lkC);
  Result := lkNone;
end;

{ Brackets left open at the end of S, skipping strings and comments the
  way the language writes them. -1 when the scan could not follow S (a
  string or block comment still open) -- reported as its own reason. }
function OpenBrackets(const S: string; Lang: TLangKind; out StillInString: Boolean): Integer;
var
  i, N: Integer;
  C: Char;
  Q: string;      { the open quote: ', ", `, ''' or """ }
  InLineCmt, InBlock, InBrace: Boolean;
begin
  Result := 0;
  StillInString := False;
  N := Length(S);
  Q := '';
  InLineCmt := False; InBlock := False; InBrace := False;
  i := 1;
  while i <= N do
  begin
    C := S[i];
    if InLineCmt then
    begin
      if C = #10 then InLineCmt := False;
      Inc(i); Continue;
    end;
    if InBlock then
    begin
      if (Lang = lkPas) and (C = '*') and (i < N) and (S[i + 1] = ')') then
      begin InBlock := False; Inc(i, 2); Continue; end;
      if (Lang = lkC) and (C = '*') and (i < N) and (S[i + 1] = '/') then
      begin InBlock := False; Inc(i, 2); Continue; end;
      Inc(i); Continue;
    end;
    if InBrace then
    begin
      if C = '}' then InBrace := False;
      Inc(i); Continue;
    end;
    if Q <> '' then
    begin
      if (Length(Q) = 3) then
      begin
        if Copy(S, i, 3) = Q then begin Q := ''; Inc(i, 3); Continue; end;
        if C = '\' then Inc(i);
        Inc(i); Continue;
      end;
      if (C = '\') and (Lang <> lkPas) then begin Inc(i, 2); Continue; end;
      if C = Q[1] then
      begin
        if (Lang = lkPas) and (i < N) and (S[i + 1] = '''') then begin Inc(i, 2); Continue; end;
        Q := '';
      end
      else if (C = #10) and (Q <> '`') and (Lang in [lkPas, lkC]) then
        Q := '';   { an unterminated one-line string: give up on it at the line end }
      Inc(i); Continue;
    end;
    case Lang of
      lkPy, lkShell:
        begin
          if C = '#' then begin InLineCmt := True; Inc(i); Continue; end;
          if (Lang = lkPy) and ((Copy(S, i, 3) = '"""') or (Copy(S, i, 3) = '''''''')) then
          begin Q := Copy(S, i, 3); Inc(i, 3); Continue; end;
          if (C = '"') or (C = '''') then begin Q := C; Inc(i); Continue; end;
        end;
      lkC:
        begin
          if (C = '/') and (i < N) and (S[i + 1] = '/') then begin InLineCmt := True; Inc(i, 2); Continue; end;
          if (C = '/') and (i < N) and (S[i + 1] = '*') then begin InBlock := True; Inc(i, 2); Continue; end;
          if (C = '"') or (C = '''') or (C = '`') then begin Q := C; Inc(i); Continue; end;
        end;
      lkPas:
        begin
          if (C = '/') and (i < N) and (S[i + 1] = '/') then begin InLineCmt := True; Inc(i, 2); Continue; end;
          if (C = '(') and (i < N) and (S[i + 1] = '*') then begin InBlock := True; Inc(i, 2); Continue; end;
          if C = '{' then begin InBrace := True; Inc(i); Continue; end;
          if C = '''' then begin Q := C; Inc(i); Continue; end;
        end;
    end;
    if (C = '(') or (C = '[') or ((C = '{') and (Lang <> lkPas)) then Inc(Result)
    else if (C = ')') or (C = ']') or ((C = '}') and (Lang <> lkPas)) then Dec(Result);
    Inc(i);
  end;
  StillInString := (Length(Q) = 3) or (Q = '`') or InBlock or InBrace;
end;

function ContentLooksTruncated(const Content, Path: string; out Reason: string): Boolean;
const
  Marks: array[0..13] of string = ('(truncated', '[truncated', '<truncated',
    '... rest of', '...rest of', 'rest of the code', 'rest of the file',
    'rest of file unchanged', 'remaining code unchanged', 'rest unchanged',
    '... existing code', '...existing code', '(rest omitted', '[rest omitted');
var
  Low: string;
  i, Open: Integer;
  Lang: TLangKind;
  InStr: Boolean;
begin
  Result := False;
  Reason := '';
  if Trim(Content) = '' then Exit;
  Low := LowerCase(Content);
  for i := 0 to High(Marks) do
    if Pos(Marks[i], Low) > 0 then
    begin
      Reason := 'it contains the placeholder "' + Marks[i] + '"';
      Exit(True);
    end;
  Lang := LangOf(Path);
  if Lang = lkNone then Exit;
  Open := OpenBrackets(Content, Lang, InStr);
  if InStr then
  begin
    Reason := 'a string or comment is still open at the end';
    Exit(True);
  end;
  if Open > 0 then
  begin
    Reason := Format('%d bracket(s) are still open at the end', [Open]);
    Exit(True);
  end;
end;

function DetectTruncatedWrite(const Ev: TGuideToolEvent; out Msg: string): Boolean;
var
  Content, Reason, Path: string;
begin
  Result := False;
  Msg := '';
  if Ev.Phase = gpFinish then Exit;
  if not ((Ev.Name = 'write_file') or (Ev.Name = 'fs_write') or
          (Ev.Name = 'append_file') or (Ev.Name = 'edit_file')) then Exit;
  Path := Ev.Path;
  if Path = '' then Path := JsonArgStr(Ev.Args, 'path');
  if (Ev.Phase = gpResult) and
     ((Pos('truncat', LowerCase(Ev.Err)) > 0) or (Pos('truncat', LowerCase(Ev.ResultText)) > 0)) then
  begin
    Msg := Format('%s on %s reported a truncated write. Read the file back, ' +
                  'finish what is missing, and write long files in parts (write_file, ' +
                  'then append_file).', [Ev.Name, Path]);
    Exit(True);
  end;
  if (Ev.Phase = gpResult) and (Ev.Err <> '') then Exit;
  if Ev.Name = 'edit_file' then
  begin
    { an edit's piece is a fragment; only a placeholder says it was cut }
    Content := JsonArgStr(Ev.Args, 'new_text');
    if Content = '' then Content := JsonArgStr(Ev.Args, 'new_string');
    if not ContentLooksTruncated(Content, '', Reason) then Exit;
  end
  else
  begin
    if Ev.Name = 'append_file' then Exit;   { a part of a file, by design }
    Content := JsonArgStr(Ev.Args, 'content');
    if not ContentLooksTruncated(Content, Path, Reason) then Exit;
  end;
  Msg := Format('The content for %s looks cut off: %s. Read the file back and ' +
                'finish it before going on; write long files in parts (write_file, then ' +
                'append_file) instead of one huge call.', [Path, Reason]);
  Result := True;
end;

{ ==================================================================== }
{ edit_mismatch                                                         }
{ ==================================================================== }

{ Dice coefficient of the character bigrams of two trimmed lines, 0..1. }
function LineSimilarity(const A, B: string): Double;
var
  X, Y: string;
  i, j, Hits, NA, NB: Integer;
  Used: array of Boolean;
begin
  X := LowerCase(Trim(A));
  Y := LowerCase(Trim(B));
  if (X = '') and (Y = '') then Exit(1);
  if X = Y then Exit(1);
  if (Length(X) < 2) or (Length(Y) < 2) then Exit(0);
  NA := Length(X) - 1;
  NB := Length(Y) - 1;
  if NB > 400 then NB := 400;
  if NA > 400 then NA := 400;
  SetLength(Used, NB);
  for j := 0 to NB - 1 do Used[j] := False;
  Hits := 0;
  for i := 1 to NA do
    for j := 1 to NB do
      if (not Used[j - 1]) and (X[i] = Y[j]) and (X[i + 1] = Y[j + 1]) then
      begin
        Used[j - 1] := True;
        Inc(Hits);
        Break;
      end;
  Result := (2.0 * Hits) / (NA + NB);
end;

function ClosestMatchSnippet(const FileText, OldText: string): string;
var
  FL, OL: TStringList;
  Probe: array of string;
  i, k, Best, Lo, Hi, Span: Integer;
  Score, BestScore: Double;
begin
  Result := '';
  if (FileText = '') or (Trim(OldText) = '') then Exit;
  FL := SplitLinesOf(FileText);
  OL := SplitLinesOf(OldText);
  try
    SetLength(Probe, 0);
    for i := 0 to OL.Count - 1 do
      if Trim(OL[i]) <> '' then
      begin
        SetLength(Probe, Length(Probe) + 1);
        Probe[High(Probe)] := OL[i];
        if Length(Probe) >= 5 then Break;
      end;
    if (Length(Probe) = 0) or (FL.Count = 0) then Exit;
    Best := -1;
    BestScore := -1;
    for i := 0 to FL.Count - 1 do
    begin
      if i > 20000 then Break;
      Score := 0;
      for k := 0 to High(Probe) do
        if i + k < FL.Count then
          Score := Score + LineSimilarity(FL[i + k], Probe[k]);
      if Score > BestScore then
      begin
        BestScore := Score;
        Best := i;
      end;
    end;
    if (Best < 0) or (BestScore / Length(Probe) < 0.25) then Exit;
    Span := OL.Count;
    if Span < 1 then Span := 1;
    Lo := Best - 2;
    if Lo < 0 then Lo := 0;
    Hi := Best + Span + 1;
    if Hi > FL.Count - 1 then Hi := FL.Count - 1;
    if Hi - Lo > 14 then Hi := Lo + 14;
    for i := Lo to Hi do
      Result := Result + Format('%5d: %s', [i + 1, FL[i]]) + #10;
  finally
    FL.Free;
    OL.Free;
  end;
end;

function DetectEditMismatch(const Ev: TGuideToolEvent; out Msg: string): Boolean;
var
  OldText, Snip, Path: string;
begin
  Result := False;
  Msg := '';
  if Ev.Phase <> gpResult then Exit;
  if Ev.Name <> 'edit_file' then Exit;
  if Pos('not found', LowerCase(Ev.Err)) = 0 then Exit;
  Path := Ev.Path;
  if Path = '' then Path := JsonArgStr(Ev.Args, 'path');
  OldText := JsonArgStr(Ev.Args, 'old_text');
  if OldText = '' then OldText := JsonArgStr(Ev.Args, 'old_string');
  Snip := ClosestMatchSnippet(Ev.FileText, OldText);
  if Snip <> '' then
    Msg := Format('old_text was not found in %s. The lines closest to it in the ' +
                  'file now are:' + #10 + '%s' + 'Copy old_text from these lines exactly ' +
                  '(without the line-number prefixes) and retry; do not guess.',
                  [Path, Snip])
  else
    Msg := Format('old_text was not found in %s, and nothing in the file looks ' +
                  'close to it. read_file the part you mean to change, then copy ' +
                  'old_text from it exactly.', [Path]);
  Result := True;
end;

{ ==================================================================== }
{ shell_file_patch                                                      }
{ ==================================================================== }

function ShellPatchTarget(const Cmd: string; out Kind, Target: string): Boolean;
var
  W: TStringArray;
  i, j, SegEnd: Integer;
  Cw, A: string;

  function SourceArgIn(FromIdx, ToIdx: Integer): string;
  var
    k: Integer;
  begin
    Result := '';
    for k := FromIdx to ToIdx do
      if (Pos('-', W[k]) <> 1) and IsSourceExt(LowerExt(W[k])) then Exit(W[k]);
  end;

begin
  Result := False;
  Kind := '';
  Target := '';
  W := ShellWords(Cmd);
  i := 0;
  while i <= High(W) do
  begin
    SegEnd := i;
    while (SegEnd <= High(W)) and not IsOpWord(W[SegEnd]) do Inc(SegEnd);
    Dec(SegEnd);
    if i <= SegEnd then
    begin
      Cw := BaseWord(W[i]);
      if Cw = 'sed' then
        for j := i + 1 to SegEnd do
        begin
          A := W[j];
          if (A = '--in-place') or (Pos('--in-place=', A) = 1) or
             ((Length(A) >= 2) and (A[1] = '-') and (A[2] <> '-') and (Pos('i', A) > 0)
              and (Pos('e', A) <> 2)) then
          begin
            Target := SourceArgIn(j + 1, SegEnd);
            if Target <> '' then begin Kind := 'sed -i'; Exit(True); end;
          end;
        end;
      if Cw = 'perl' then
        for j := i + 1 to SegEnd do
        begin
          A := W[j];
          if (Length(A) >= 2) and (A[1] = '-') and (Pos('i', A) > 0) then
          begin
            Target := SourceArgIn(j + 1, SegEnd);
            if Target <> '' then begin Kind := 'perl -pi'; Exit(True); end;
          end;
        end;
      if Cw = 'tee' then
      begin
        Target := SourceArgIn(i + 1, SegEnd);
        if Target <> '' then begin Kind := 'tee'; Exit(True); end;
      end;
      for j := i to SegEnd - 1 do
        if ((W[j] = '>') or (W[j] = '>>')) and IsSourceExt(LowerExt(W[j + 1])) then
        begin
          Target := W[j + 1];
          Kind := 'shell redirection (' + W[j] + ')';
          Exit(True);
        end;
    end;
    i := SegEnd + 2;
  end;
end;

function DetectShellFilePatch(const Ev: TGuideToolEvent; out Msg: string): Boolean;
var
  Kind, Target: string;
begin
  Result := False;
  Msg := '';
  if Ev.Phase = gpFinish then Exit;
  if Ev.Command = '' then Exit;
  if not ShellPatchTarget(Ev.Command, Kind, Target) then Exit;
  Msg := Format('%s changes the source file %s through the shell. Use edit_file ' +
                '(exact old_text -> new_text) or write_file for source files: they ' +
                'check that the text matched and show the result, while a shell ' +
                'patch that matches nothing changes nothing and says nothing.',
                [Kind, Target]);
  Result := True;
end;

{ ==================================================================== }
{ tests_regressed / green_unread_diff / repeat_failure                  }
{ ==================================================================== }

function EditedSince(const F: TGuideFacts; CallNo, Max: Integer): string;
var
  i, N: Integer;
begin
  Result := '';
  N := 0;
  for i := 0 to High(F.Files) do
    if F.Files[i].LastEdit > CallNo then
    begin
      Inc(N);
      if N > Max then begin Result := Result + ', ...'; Break; end;
      if Result <> '' then Result := Result + ', ';
      Result := Result + F.Files[i].Display;
    end;
end;

function LastPassOf(const F: TGuideFacts; const Key: string): Integer;
var
  i: Integer;
begin
  Result := -1;
  for i := High(F.Runs) downto 0 do
    if (F.Runs[i].Key = Key) and (F.Runs[i].ExitCode = 0) then Exit(i);
end;

function DetectTestsRegressed(const Ev: TGuideToolEvent; const F: TGuideFacts; out Msg: string): Boolean;
var
  i, P: Integer;
  Key, Shown, Files: string;
begin
  Result := False;
  Msg := '';
  if Ev.Phase = gpResult then
  begin
    if (Ev.Command = '') or (Ev.ExitCode <= 0) then Exit;
    if ClassifyCheckCommand(Ev.Command) <> gckTest then Exit;
    Key := NormalizeCommandKey(Ev.Command);
    Shown := OneLine(Ev.Command, 120);
  end
  else if Ev.Phase = gpFinish then
  begin
    { the turn ends on a failing test run that passed before }
    Key := '';
    for i := High(F.Runs) downto 0 do
      if F.Runs[i].Check = gckTest then
      begin
        if F.Runs[i].ExitCode > 0 then
        begin
          Key := F.Runs[i].Key;
          Shown := F.Runs[i].Display;
        end;
        Break;
      end;
    if Key = '' then Exit;
  end
  else Exit;
  P := LastPassOf(F, Key);
  if P < 0 then Exit;
  Files := EditedSince(F, F.Runs[P].CallNo, 6);
  if Files <> '' then
    Msg := Format('`%s` passed earlier in this turn and fails now. The changes since ' +
                  'then (%s) broke it: read the failure and fix the cause before ' +
                  'going on -- do not weaken the test.', [Shown, Files])
  else
    Msg := Format('`%s` passed earlier in this turn and fails now. Read the failure ' +
                  'and fix the cause before going on -- do not weaken the test.', [Shown]);
  Result := True;
end;

function UnreadChanged(const F: TGuideFacts; Max: Integer): string;
var
  i, N: Integer;
begin
  Result := '';
  N := 0;
  for i := 0 to High(F.Files) do
    if (F.Files[i].LastEdit > 0) and (F.Files[i].LastRead < F.Files[i].LastEdit) then
    begin
      Inc(N);
      if N > Max then begin Result := Result + ', ...'; Break; end;
      if Result <> '' then Result := Result + ', ';
      Result := Result + F.Files[i].Display;
    end;
end;

function DetectGreenUnreadDiff(const Ev: TGuideToolEvent; const F: TGuideFacts; out Msg: string): Boolean;
var
  Files: string;
begin
  Result := False;
  Msg := '';
  if F.EditCount = 0 then Exit;
  if Ev.Phase = gpResult then
  begin
    if (Ev.Command = '') or (Ev.ExitCode <> 0) then Exit;
    if ClassifyCheckCommand(Ev.Command) <> gckTest then Exit;
  end
  else if Ev.Phase = gpFinish then
  begin
    if not EvidenceAfterLastEdit(F) then Exit;
  end
  else Exit;
  Files := UnreadChanged(F, 6);
  if Files = '' then Exit;
  Msg := Format('The tests pass, but you have not read %s since you changed it. ' +
                'Passing tests only cover what they test: read the changed code once ' +
                '(read_file, "force":true if it says you already have it) and check it ' +
                'against every requirement and edge case in the brief -- empty input, ' +
                'bounds, errors, types -- before you finish.', [Files]);
  Result := True;
end;

function DetectRepeatFailure(const Ev: TGuideToolEvent; const F: TGuideFacts; out Msg: string): Boolean;
var
  i, N: Integer;
  Key, Shown: string;
begin
  Result := False;
  Msg := '';
  if Ev.Phase <> gpResult then Exit;
  if Ev.Command <> '' then
  begin
    if Ev.ExitCode <= 0 then Exit;
    Key := NormalizeCommandKey(Ev.Command);
    Shown := OneLine(Ev.Command, 120);
  end
  else
  begin
    if Ev.Err = '' then Exit;
    Key := 'tool:' + Ev.Name + ':' + Ev.Args;
    Shown := Ev.Name + ' ' + OneLine(Ev.Args, 100);
  end;
  N := 1;
  for i := 0 to High(F.Runs) do
    if (F.Runs[i].Key = Key) and (F.Runs[i].ExitCode <> 0) then Inc(N);
  if (N < 3) or (N mod 3 <> 0) then Exit;
  Msg := Format('`%s` has now failed %d times. Running it again will not change the ' +
                'result: read the error, change the code or the approach, or say ' +
                'what is blocking you.', [Shown, N]);
  Result := True;
end;

{ ==================================================================== }
{ repeat_call / no_changes / tool_search_miss                           }
{ ==================================================================== }

function GuideCallKey(const Name, Args, Command: string): string;
begin
  if Command <> '' then Result := 'sh:' + NormalizeCommandKey(Command)
  else Result := 'tool:' + Name + ':' + Args;
end;

function DetectRepeatCall(const Ev: TGuideToolEvent; const F: TGuideFacts; out Msg: string): Boolean;
var
  i, N: Integer;
  Key, Shown: string;
begin
  Result := False;
  Msg := '';
  if Ev.Phase <> gpResult then Exit;
  { a failing repeat is repeat_failure's }
  if Ev.Command <> '' then
  begin
    if Ev.ExitCode > 0 then Exit;
    Shown := OneLine(Ev.Command, 120);
  end
  else
  begin
    if Ev.Err <> '' then Exit;
    Shown := Ev.Name + ' ' + OneLine(Ev.Args, 100);
  end;
  Key := GuideCallKey(Ev.Name, Ev.Args, Ev.Command);
  N := 1;
  for i := 0 to High(F.Calls) do
    if (F.Calls[i].Key = Key) and (F.Calls[i].CallNo > F.LastEdit) then Inc(N);
  if (N < 3) or (N mod 3 <> 0) then Exit;
  Msg := Format('You have made the same call (`%s`) %d times, and nothing changed in ' +
                'between, so it will keep giving the same answer. Do not call it again: ' +
                'use what it returned and take the next step -- for a code task that is ' +
                'usually writing the file with write_file or edit_file.', [Shown, N]);
  Result := True;
end;

function BriefAsksForChange(const Brief: string; out Files: string): Boolean;
const
  Verbs: array[0..13] of string = ('implement', 'fix', 'write', 'add', 'create',
    'build', 'change', 'update', 'refactor', 'make', 'rename', 'remove', 'edit', 'port');
var
  L, W: string;
  i, N: Integer;
  Words: TStringList;

  function Strip(const S: string): string;
  var
    a, b: Integer;
  begin
    a := 1;
    b := Length(S);
    while (a <= b) and CharInSet(S[a], ['`', '''', '"', '(', '[', '<', '*']) do Inc(a);
    while (b >= a) and CharInSet(S[b], ['`', '''', '"', ')', ']', '>', ',', ';', ':',
                                        '.', '!', '?', '*']) do Dec(b);
    Result := Copy(S, a, b - a + 1);
  end;

begin
  Files := '';
  Result := False;
  L := StringReplace(StringReplace(Brief, #13, ' ', [rfReplaceAll]), #10, ' ', [rfReplaceAll]);
  L := StringReplace(L, #9, ' ', [rfReplaceAll]);
  Words := SplitToList(L, ' ');
  try
    N := 0;
    for i := 0 to Words.Count - 1 do
    begin
      W := Strip(Words[i]);
      if W = '' then Continue;
      if (Pos('.', W) > 1) and IsSourceExt(LowerExt(W)) and (Pos('://', W) = 0) then
      begin
        Result := True;
        if (N < 4) and (Pos(W, Files) = 0) then
        begin
          if Files <> '' then Files := Files + ', ';
          Files := Files + W;
          Inc(N);
        end;
      end;
    end;
    if Result then Exit;
    for i := 0 to Words.Count - 1 do
    begin
      W := LowerCase(Strip(Words[i]));
      for N := Low(Verbs) to High(Verbs) do
        if W = Verbs[N] then Exit(True);
    end;
  finally
    Words.Free;
  end;
end;

function DetectNoChanges(const Ev: TGuideToolEvent; const F: TGuideFacts; out Msg: string): Boolean;
var
  Files: string;
begin
  Result := False;
  Msg := '';
  if Ev.Phase <> gpFinish then Exit;
  if F.EditCount > 0 then Exit;
  if not BriefAsksForChange(F.Brief, Files) then Exit;
  if Files <> '' then
    Msg := Format('You are finishing without changing any file, but the task asks for a ' +
                  'change (%s). The brief already says what to build, so do not ask for ' +
                  'it: write the code now with write_file (a new file) or edit_file (an ' +
                  'existing one), then run the tests.', [Files])
  else
    Msg := 'You are finishing without changing any file, but the task asks for a change. ' +
           'The brief already says what to do, so do not ask for it: make the change ' +
           'now with write_file or edit_file, then run the tests.';
  Result := True;
end;

function DetectToolSearchMiss(const Ev: TGuideToolEvent; out Msg: string): Boolean;
begin
  Result := False;
  Msg := '';
  if (Ev.Phase <> gpResult) or (Ev.Name <> 'tool_search') then Exit;
  if Pos('no deferred tools matched', LowerCase(Ev.ResultText + ' ' + Ev.Err)) = 0 then Exit;
  Msg := 'tool_search only finds extra tools that are not loaded yet. The tools for ' +
         'files and commands are already loaded: call read_file, list_dir, write_file, ' +
         'edit_file and shell_exec directly, without searching for them.';
  Result := True;
end;

function RunDetector(D: TGuideDetector; const Ev: TGuideToolEvent; const F: TGuideFacts;
                     out Msg: string): Boolean;
begin
  case D of
    gdtTruncatedWrite:  Result := DetectTruncatedWrite(Ev, Msg);
    gdtEditMismatch:    Result := DetectEditMismatch(Ev, Msg);
    gdtShellFilePatch:  Result := DetectShellFilePatch(Ev, Msg);
    gdtTestsRegressed:  Result := DetectTestsRegressed(Ev, F, Msg);
    gdtGreenUnreadDiff: Result := DetectGreenUnreadDiff(Ev, F, Msg);
    gdtRepeatFailure:   Result := DetectRepeatFailure(Ev, F, Msg);
    gdtRepeatCall:      Result := DetectRepeatCall(Ev, F, Msg);
    gdtNoChanges:       Result := DetectNoChanges(Ev, F, Msg);
    gdtToolSearchMiss:  Result := DetectToolSearchMiss(Ev, Msg);
  else
    begin
      Msg := '';
      Result := False;
    end;
  end;
end;

function FileIndex(var F: TGuideFacts; const Key, Display: string): Integer;
var
  i: Integer;
begin
  for i := 0 to High(F.Files) do
    if F.Files[i].Key = Key then Exit(i);
  SetLength(F.Files, Length(F.Files) + 1);
  Result := High(F.Files);
  F.Files[Result].Key := Key;
  F.Files[Result].Display := Display;
  F.Files[Result].LastEdit := 0;
  F.Files[Result].LastRead := 0;
end;

procedure NoteGuideEvent(var F: TGuideFacts; const Ev: TGuideToolEvent;
                         const Keys, Displays: TStringArray; Landed: Boolean);
var
  i, Idx: Integer;
  Kind, Target: string;
  R: TGuideRunFact;
begin
  if Ev.Phase <> gpResult then Exit;
  if IsFileWriteTool(Ev.Name) then
  begin
    if Landed and (Ev.Err = '') and not Ev.Cancelled then
      for i := 0 to High(Keys) do
      begin
        Idx := FileIndex(F, Keys[i], Displays[i]);
        F.Files[Idx].LastEdit := Ev.CallNo;
        F.LastEdit := Ev.CallNo;
        Inc(F.EditCount);
      end;
  end
  else if IsFileReadTool(Ev.Name) then
  begin
    if (Ev.Err = '') and not Ev.Cancelled then
      for i := 0 to High(Keys) do
      begin
        Idx := FileIndex(F, Keys[i], Displays[i]);
        F.Files[Idx].LastRead := Ev.CallNo;
      end;
  end;
  if Ev.Cancelled then Exit;
  SetLength(F.Calls, Length(F.Calls) + 1);
  F.Calls[High(F.Calls)].Key := GuideCallKey(Ev.Name, Ev.Args, Ev.Command);
  F.Calls[High(F.Calls)].CallNo := Ev.CallNo;
  if Ev.Command <> '' then
  begin
    R.Key := NormalizeCommandKey(Ev.Command);
    R.Display := OneLine(Ev.Command, 120);
    R.Check := ClassifyCheckCommand(Ev.Command);
    R.ExitCode := Ev.ExitCode;
    if (R.ExitCode < 0) and (Ev.Err <> '') then R.ExitCode := 1;
    R.CallNo := Ev.CallNo;
    SetLength(F.Runs, Length(F.Runs) + 1);
    F.Runs[High(F.Runs)] := R;
    { a shell patch that ran is a change like any other }
    if Landed and (Ev.ExitCode = 0) and ShellPatchTarget(Ev.Command, Kind, Target) then
      for i := 0 to High(Keys) do
      begin
        Idx := FileIndex(F, Keys[i], Displays[i]);
        F.Files[Idx].LastEdit := Ev.CallNo;
        F.LastEdit := Ev.CallNo;
        Inc(F.EditCount);
      end;
  end
  else if Ev.Err <> '' then
  begin
    R.Key := 'tool:' + Ev.Name + ':' + Ev.Args;
    R.Display := Ev.Name;
    R.Check := gckNone;
    R.ExitCode := 1;
    R.CallNo := Ev.CallNo;
    SetLength(F.Runs, Length(F.Runs) + 1);
    F.Runs[High(F.Runs)] := R;
  end;
end;

{ ==================================================================== }
{ the finish gate                                                       }
{ ==================================================================== }

function EvidenceAfterLastEdit(const F: TGuideFacts): Boolean;
var
  i: Integer;
begin
  Result := False;
  for i := High(F.Runs) downto 0 do
  begin
    if F.Runs[i].CallNo <= F.LastEdit then Exit;
    if (F.Runs[i].Check <> gckNone) and (F.Runs[i].ExitCode = 0) then Exit(True);
  end;
end;

function ChangedFilesList(const F: TGuideFacts; Max: Integer): string;
begin
  Result := EditedSince(F, 0, Max);
end;

function GateCheck(const G: TGuideConfig; const F: TGuideFacts;
                   var S: TGuideGateState; out Msg: string): Boolean;
var
  NeedEvidence, NeedReq: Boolean;
begin
  Result := False;
  Msg := '';
  if G.FinishGate = gfgOff then Exit;
  if F.EditCount = 0 then Exit;
  NeedEvidence := (not EvidenceAfterLastEdit(F)) and (S.Nudges < G.GateMaxNudges);
  NeedReq := (G.FinishGate = gfgRequirements) and not S.ReqAsked;
  if not (NeedEvidence or NeedReq) then Exit;
  if NeedEvidence then
  begin
    Inc(S.Nudges);
    Msg := Format('You changed %s, but no test or build command has passed since your ' +
                  'last edit. Run the project''s tests (or its build) now and fix what ' +
                  'fails before you finish. If nothing can check it, say so plainly in ' +
                  'your answer.', [ChangedFilesList(F, 6)]);
  end;
  if NeedReq then
  begin
    S.ReqAsked := True;
    if Msg <> '' then Msg := Msg + #10#10;
    Msg := Msg + 'Before you finish, list every requirement in the brief, one per line, ' +
           'each next to the check that covers it (a test name, or the command and what ' +
           'it showed). Write "not covered" where nothing does, then cover those and run ' +
           'the checks again.';
  end;
  Result := True;
end;

{ ==================================================================== }
{ the self-review                                                       }
{ ==================================================================== }

function ReviewSystemPrompt: string;
begin
  Result :=
    'You review a change another session made to a code base. You see only the ' +
    'task brief and the diff of what it changed, nothing else. Check the diff ' +
    'against every requirement and edge case the brief states: cases not ' +
    'handled, wrong results, missing error handling, input validation the brief ' +
    'asks for, cut-off or placeholder code. Ignore style and naming.' + #10#10 +
    'Answer in exactly this format. The first line is the verdict:' + #10 +
    'VERDICT: pass' + #10 +
    'or' + #10 +
    'VERDICT: fail' + #10 +
    '- <file>: <what is wrong> (the brief asks: <requirement>)' + #10 +
    '- ...' + #10#10 +
    'List issues only with fail: at most 8, one line each, only real defects ' +
    'you can point to in the diff. Say pass when the diff does what the brief asks.';
end;

function ReviewUserMessage(const Brief, Diff: string): string;
begin
  Result := '## Brief' + #10#10 + Brief + #10#10 + '## Diff' + #10#10 +
            '```diff' + #10 + Diff + #10 + '```' + #10#10 +
            'Give your verdict in the format above.';
end;

function ParseVerdict(const Reply: string; out Issues: string): TGuideVerdict;
var
  L: TStringList;
  i, j, P: Integer;
  S, Rest: string;
begin
  Result := gvUnknown;
  Issues := '';
  L := SplitLinesOf(Reply);
  try
    for i := 0 to L.Count - 1 do
    begin
      S := L[i];
      S := StringReplace(S, '*', '', [rfReplaceAll]);
      S := StringReplace(S, '#', '', [rfReplaceAll]);
      S := StringReplace(S, '`', '', [rfReplaceAll]);
      S := Trim(S);
      P := Pos('VERDICT', UpperCase(S));
      if P <> 1 then Continue;
      Rest := Trim(Copy(S, 8, MaxInt));
      if (Rest = '') or (Rest[1] <> ':') then Continue;
      Rest := LowerCase(Trim(Copy(Rest, 2, MaxInt)));
      if Pos('pass', Rest) = 1 then Result := gvPass
      else if Pos('fail', Rest) = 1 then Result := gvFail
      else Continue;
      for j := i + 1 to L.Count - 1 do
        if Trim(L[j]) <> '' then Issues := Issues + TrimRight(L[j]) + #10;
      Issues := Utf8SafeTruncate(Trim(Issues), 4000);
      Exit;
    end;
  finally
    L.Free;
  end;
end;

function RepairMessage(const Issues: string): string;
begin
  Result := GuideNotePrefix + 'A fresh review of your diff against the brief found ' +
    'problems:' + #10 + Issues + #10#10 +
    'The reviewer saw only the brief and the diff, not the files or the tests. Fix ' +
    'the issues that are real (read the code to check), run the checks again, then ' +
    'finish with a short summary.';
end;

{ ==================================================================== }
{ brief and diff                                                        }
{ ==================================================================== }

function ExtractBrief(const Messages: array of TMessage): string;
var
  i: Integer;
  T, Fallback: string;
begin
  Result := '';
  Fallback := '';
  for i := High(Messages) downto Low(Messages) do
    if Messages[i].Role = mrUser then
    begin
      T := Trim(Messages[i].Content);
      if Fallback = '' then Fallback := T;
      if Length(T) >= 24 then
      begin
        Result := T;
        Break;
      end;
    end;
  if Result = '' then Result := Fallback;
  Result := Utf8SafeTruncate(Result, GuideMaxBriefChars);
end;

(* A unified diff of one file, as the review reads it: the changed lines
   with 3 lines of context, in separate hunks, so two edits far apart do
   not show as one block that repeats everything between them. The lines
   common to both sides come from a longest-common-subsequence table over
   the part between the shared top and bottom; a file too big for that
   table (over 4M cells) falls back to one block for that part. At most
   MaxChanged changed lines are shown per file. *)
function SimpleFileDiff(const Display, Before, After: string;
                        BeforeExisted, AfterExists: Boolean): string;
const
  MaxChanged = 400;
  Ctx = 3;
  MaxCells = 4000000;
type
  TOp = record
    Kind: Char;          { ' ', '-', '+' }
    Text: string;
    ALine, BLine: Integer;   { 1-based line before / after this op }
  end;
var
  A, B: TStringList;
  Ops: array of TOp;
  NOps: Integer;
  Pre, Suf, n, m, i, j, k, W, Shown, GStart, GEnd, Lo, Hi, ACnt, BCnt: Integer;
  L: array of Integer;
  Changed: array of Integer;
  NCh: Integer;
  Hunk: string;

  procedure Add(Kind: Char; const Text: string; AL, BL: Integer);
  begin
    if NOps >= Length(Ops) then SetLength(Ops, Length(Ops) * 2 + 16);
    Ops[NOps].Kind := Kind;
    Ops[NOps].Text := Text;
    Ops[NOps].ALine := AL;
    Ops[NOps].BLine := BL;
    Inc(NOps);
  end;

begin
  Result := '';
  if (Before = After) and (BeforeExisted = AfterExists) then Exit;
  A := SplitLinesOf(Before);
  B := SplitLinesOf(After);
  try
    if not BeforeExisted then A.Clear;
    if not AfterExists then B.Clear;
    Pre := 0;
    while (Pre < A.Count) and (Pre < B.Count) and (A[Pre] = B[Pre]) do Inc(Pre);
    Suf := 0;
    while (Suf < A.Count - Pre) and (Suf < B.Count - Pre) and
          (A[A.Count - 1 - Suf] = B[B.Count - 1 - Suf]) do Inc(Suf);
    n := A.Count - Pre - Suf;
    m := B.Count - Pre - Suf;
    NOps := 0;
    SetLength(Ops, 0);
    for i := 0 to Pre - 1 do Add(' ', A[i], i + 1, i + 1);
    if (Int64(n + 1) * Int64(m + 1) <= MaxCells) and (n > 0) and (m > 0) then
    begin
      { L[i*W+j] = LCS length of A-middle[i..] and B-middle[j..] }
      W := m + 1;
      SetLength(L, (n + 1) * W);
      for i := n downto 0 do
        for j := m downto 0 do
          if (i = n) or (j = m) then L[i * W + j] := 0
          else if A[Pre + i] = B[Pre + j] then
            L[i * W + j] := L[(i + 1) * W + j + 1] + 1
          else if L[(i + 1) * W + j] >= L[i * W + j + 1] then
            L[i * W + j] := L[(i + 1) * W + j]
          else
            L[i * W + j] := L[i * W + j + 1];
      i := 0;
      j := 0;
      while (i < n) or (j < m) do
        if (i < n) and (j < m) and (A[Pre + i] = B[Pre + j]) then
        begin
          Add(' ', A[Pre + i], Pre + i + 1, Pre + j + 1);
          Inc(i); Inc(j);
        end
        else if (j >= m) or ((i < n) and (L[(i + 1) * W + j] >= L[i * W + j + 1])) then
        begin
          Add('-', A[Pre + i], Pre + i + 1, Pre + j + 1);
          Inc(i);
        end
        else
        begin
          Add('+', B[Pre + j], Pre + i + 1, Pre + j + 1);
          Inc(j);
        end;
      SetLength(L, 0);
    end
    else
    begin
      for i := 0 to n - 1 do Add('-', A[Pre + i], Pre + i + 1, Pre + 1);
      for j := 0 to m - 1 do Add('+', B[Pre + j], Pre + n + 1, Pre + j + 1);
    end;
    for i := 0 to Suf - 1 do
      Add(' ', A[Pre + n + i], Pre + n + i + 1, Pre + m + i + 1);

    if BeforeExisted then Result := '--- a/' + Display + #10
    else Result := '--- /dev/null' + #10;
    if AfterExists then Result := Result + '+++ b/' + Display + #10
    else Result := Result + '+++ /dev/null' + #10;

    NCh := 0;
    SetLength(Changed, NOps);
    for k := 0 to NOps - 1 do
      if Ops[k].Kind <> ' ' then begin Changed[NCh] := k; Inc(NCh); end;
    Shown := 0;
    k := 0;
    while k < NCh do
    begin
      GStart := Changed[k];
      GEnd := Changed[k];
      while (k + 1 < NCh) and (Changed[k + 1] - GEnd <= 2 * Ctx + 1) do
      begin
        Inc(k);
        GEnd := Changed[k];
      end;
      Lo := GStart - Ctx;
      if Lo < 0 then Lo := 0;
      Hi := GEnd + Ctx;
      if Hi > NOps - 1 then Hi := NOps - 1;
      ACnt := 0;
      BCnt := 0;
      Hunk := '';
      for i := Lo to Hi do
      begin
        if Ops[i].Kind <> '+' then Inc(ACnt);
        if Ops[i].Kind <> '-' then Inc(BCnt);
        if Ops[i].Kind <> ' ' then
        begin
          Inc(Shown);
          if Shown > MaxChanged then Continue;
        end;
        Hunk := Hunk + Ops[i].Kind + Ops[i].Text + #10;
      end;
      Result := Result + Format('@@ -%d,%d +%d,%d @@',
        [Ops[Lo].ALine, ACnt, Ops[Lo].BLine, BCnt]) + #10 + Hunk;
      if Shown > MaxChanged then
      begin
        Result := Result + Format('... (%d more changed lines not shown)',
          [NCh - MaxChanged]) + #10;
        Break;
      end;
      Inc(k);
    end;
  finally
    A.Free;
    B.Free;
  end;
end;

{ ==================================================================== }
{ TGuideTurn                                                            }
{ ==================================================================== }

constructor TGuideTurn.Create(const Cfg: TGuideConfig; const Workspace, Brief: string);
begin
  inherited Create;
  FCfg := Cfg;
  FWorkspace := Workspace;
  FBrief := Brief;
  FFacts.Brief := Brief;
  { the class's fields start zeroed }
  FStats.Active := True;
  FCallNo := 0;
  FReviewForced := False;
  FLastVerdict := gvUnknown;
end;

function TGuideTurn.KeyOf(const Path: string): string;
var
  Saved: string;
begin
  if Trim(Path) = '' then Exit('');
  if FWorkspace = '' then
    Exit(ExpandFileName(ResolveWorkspacePath(Path)));
  Saved := ThreadSandboxWorkspace;
  SetThreadSandboxWorkspace(FWorkspace);
  try
    Result := ExpandFileName(ResolveWorkspacePath(Path));
  finally
    SetThreadSandboxWorkspace(Saved);
  end;
end;

procedure TGuideTurn.Snapshot(const Path: string);
var
  K: string;
  i: Integer;
  S: TGuideSnapshot;
begin
  K := KeyOf(Path);
  if K = '' then Exit;
  for i := 0 to High(FSnaps) do
    if FSnaps[i].Key = K then Exit;
  if Length(FSnaps) >= 64 then Exit;
  S.Key := K;
  S.Display := Path;
  S.Existed := FileExists(K);
  S.Before := '';
  if S.Existed then
  try
    S.Before := ReadFileText(K);
  except
    S.Before := '';
  end;
  SetLength(FSnaps, Length(FSnaps) + 1);
  FSnaps[High(FSnaps)] := S;
end;

function TGuideTurn.EventFor(const Call: TToolCall; Phase: TGuidePhase): TGuideToolEvent;
var
  P: TStringArray;
begin
  Result := Default(TGuideToolEvent);
  Result.Phase := Phase;
  Result.Name := Call.Func.Name;
  Result.Args := Call.Func.Arguments;
  Result.ExitCode := -1;
  if Result.Name = 'shell_exec' then
    Result.Command := JsonArgStr(Result.Args, 'command');
  P := ToolTargetPaths(Result.Name, Result.Args);
  if Length(P) > 0 then Result.Path := P[0];
end;

function TGuideTurn.Fire(const Rule: TGuideRule; const DetMsg: string): string;
begin
  GuideBumpFire(FStats, Rule.Id);
  LogInfo('guide: rule "%s" (%s on %s) fired (%d/%d)',
          [Rule.Id, GuideDetectorName(Rule.When), GuideOnName(Rule.OnEvent),
           GuideFireCount(FStats, Rule.Id), Rule.MaxFires]);
  if Rule.Action = gdReview then FReviewForced := True;
  if Rule.Message <> '' then Result := Rule.Message else Result := DetMsg;
end;

function TGuideTurn.BeforeCall(const Call: TToolCall; out Refusal: string): Boolean;
var
  Ev: TGuideToolEvent;
  i: Integer;
  Msg, Txt, Kind, Target: string;
  P: TStringArray;
begin
  Result := False;
  Refusal := '';
  Ev := EventFor(Call, gpCall);
  Ev.CallNo := FCallNo + 1;
  for i := 0 to High(FCfg.Rules) do
  begin
    if FCfg.Rules[i].OnEvent <> goToolCall then Continue;
    if GuideFireCount(FStats, FCfg.Rules[i].Id) >= FCfg.Rules[i].MaxFires then Continue;
    if not RunDetector(FCfg.Rules[i].When, Ev, FFacts, Msg) then Continue;
    Txt := Fire(FCfg.Rules[i], Msg);
    if FCfg.Rules[i].Action = gdRefuse then
    begin
      Refusal := 'refused by guide rule "' + FCfg.Rules[i].Id + '": ' + Txt +
                 ' (Nothing was run.)';
      Exit(True);
    end;
    SetLength(FPending, Length(FPending) + 1);
    FPending[High(FPending)].CallId := Call.Id;
    FPending[High(FPending)].Text := Txt;
  end;
  { what the file looked like before this turn touched it, for the diff }
  if IsFileWriteTool(Ev.Name) then
  begin
    P := ToolTargetPaths(Ev.Name, Ev.Args);
    for i := 0 to High(P) do Snapshot(P[i]);
  end
  else if (Ev.Command <> '') and ShellPatchTarget(Ev.Command, Kind, Target) then
    Snapshot(Target);
end;

function TGuideTurn.AfterResult(const Call: TToolCall; const ResultText, Err: string;
                                Cancelled, Landed: Boolean): string;
var
  Ev: TGuideToolEvent;
  i: Integer;
  Msg, Kind, Target: string;
  Keys, Disp, P: TStringArray;

  procedure Add(const S: string);
  begin
    if S = '' then Exit;
    if Result <> '' then Result := Result + #10#10;
    Result := Result + GuideNotePrefix + S;
  end;

begin
  Result := '';
  Inc(FCallNo);
  Ev := EventFor(Call, gpResult);
  Ev.CallNo := FCallNo;
  Ev.ResultText := ResultText;
  Ev.Err := Err;
  Ev.Cancelled := Cancelled;
  if Ev.Command <> '' then Ev.ExitCode := ShellExitCode(ResultText);
  if (Ev.Name = 'edit_file') and (Pos('not found', LowerCase(Err)) > 0) and (Ev.Path <> '') then
    try
      if FileExists(KeyOf(Ev.Path)) then Ev.FileText := ReadFileText(KeyOf(Ev.Path));
    except
      Ev.FileText := '';
    end;

  for i := 0 to High(FPending) do
    if FPending[i].CallId = Call.Id then
    begin
      Add(FPending[i].Text);
      FPending[i].CallId := #0;   { used }
    end;

  if not Cancelled then
    for i := 0 to High(FCfg.Rules) do
    begin
      if FCfg.Rules[i].OnEvent <> goToolResult then Continue;
      if GuideFireCount(FStats, FCfg.Rules[i].Id) >= FCfg.Rules[i].MaxFires then Continue;
      if not RunDetector(FCfg.Rules[i].When, Ev, FFacts, Msg) then Continue;
      Add(Fire(FCfg.Rules[i], Msg));
    end;

  { the facts, after the detectors saw the turn as it was before this call }
  SetLength(Keys, 0);
  SetLength(Disp, 0);
  if Ev.Command <> '' then
  begin
    if ShellPatchTarget(Ev.Command, Kind, Target) then
    begin
      SetLength(P, 1);
      P[0] := Target;
    end
    else SetLength(P, 0);
  end
  else
    P := ToolTargetPaths(Ev.Name, Ev.Args);
  for i := 0 to High(P) do
  begin
    SetLength(Keys, Length(Keys) + 1);
    SetLength(Disp, Length(Disp) + 1);
    Keys[High(Keys)] := KeyOf(P[i]);
    Disp[High(Disp)] := P[i];
  end;
  NoteGuideEvent(FFacts, Ev, Keys, Disp, Landed);
end;

function TGuideTurn.OnFinish(out Nudge: string): Boolean;
var
  Ev: TGuideToolEvent;
  i: Integer;
  Msg, GateMsg: string;
begin
  Nudge := '';
  Ev := Default(TGuideToolEvent);
  Ev.Phase := gpFinish;
  Ev.ExitCode := -1;
  Ev.CallNo := FCallNo;
  for i := 0 to High(FCfg.Rules) do
  begin
    if FCfg.Rules[i].OnEvent <> goFinish then Continue;
    if GuideFireCount(FStats, FCfg.Rules[i].Id) >= FCfg.Rules[i].MaxFires then Continue;
    if not RunDetector(FCfg.Rules[i].When, Ev, FFacts, Msg) then Continue;
    if Nudge <> '' then Nudge := Nudge + #10#10;
    Nudge := Nudge + GuideNotePrefix + Fire(FCfg.Rules[i], Msg);
  end;

  FStats.FilesChanged := 0;
  for i := 0 to High(FFacts.Files) do
    if FFacts.Files[i].LastEdit > 0 then Inc(FStats.FilesChanged);

  if FCfg.FinishGate <> gfgOff then
  begin
    if GateCheck(FCfg, FFacts, FGate, GateMsg) then
    begin
      if Nudge <> '' then Nudge := Nudge + #10#10;
      Nudge := Nudge + GuideNotePrefix + GateMsg;
      FStats.GateNudges := FGate.Nudges;
      FStats.RequirementsAsked := FGate.ReqAsked;
      LogInfo('guide: finish gate (%s) sent the model back (%d/%d)',
              [GuideGateName(FCfg.FinishGate), FGate.Nudges, FCfg.GateMaxNudges]);
    end;
    if FFacts.EditCount = 0 then FStats.GateOutcome := 'no_changes'
    else if EvidenceAfterLastEdit(FFacts) then FStats.GateOutcome := 'evidence'
    else FStats.GateOutcome := 'unmet';
  end;
  Result := Nudge <> '';
end;

function TGuideTurn.ReviewWanted: Boolean;
begin
  Result := False;
  if not (FCfg.SelfReview or FReviewForced) then Exit;
  if FFacts.EditCount = 0 then Exit;
  if FStats.ReviewRuns = 0 then Exit(True);
  { another round only after a repair of a failed review, within max_repairs }
  Result := (FLastVerdict = gvFail) and (FStats.RepairTurns = FStats.ReviewRuns) and
            (FStats.RepairTurns < FCfg.MaxRepairs);
end;

function TGuideTurn.Diff: string;
var
  i: Integer;
  Now_, Part: string;
  Exists: Boolean;
begin
  Result := '';
  for i := 0 to High(FSnaps) do
  begin
    Exists := FileExists(FSnaps[i].Key);
    Now_ := '';
    if Exists then
    try
      Now_ := ReadFileText(FSnaps[i].Key);
    except
      Now_ := '';
    end;
    Part := SimpleFileDiff(FSnaps[i].Display, FSnaps[i].Before, Now_,
                           FSnaps[i].Existed, Exists);
    if Part = '' then Continue;
    if Length(Result) + Length(Part) > GuideMaxDiffChars then
    begin
      Result := Result + '[diff cut: more changed files follow]' + #10;
      Break;
    end;
    Result := Result + Part;
  end;
  if Result = '' then Result := '(no changes to files the edit tools wrote)';
end;

procedure TGuideTurn.ReviewRequest(out Msgs: TMessageArray; out SystemPrompt: string);
begin
  SystemPrompt := ReviewSystemPrompt;
  SetLength(Msgs, 1);
  Msgs[0] := MakeMessage(mrUser, ReviewUserMessage(FBrief, Diff));
end;

function TGuideTurn.ReviewDone(StatusOk: Boolean; const Reply: string;
                               const Usage: TUsageInfo; out Repair: string): Boolean;
var
  V: TGuideVerdict;
  Issues: string;
begin
  Result := False;
  Repair := '';
  Inc(FStats.ReviewRuns);
  Inc(FStats.ReviewInputTokens, Usage.InputTokens);
  Inc(FStats.ReviewOutputTokens, Usage.OutputTokens);
  if not StatusOk then
  begin
    FStats.ReviewVerdict := 'error';
    FLastVerdict := gvUnknown;
    LogWarn('guide: the self-review call failed -- the turn ends as it is', []);
    Exit;
  end;
  V := ParseVerdict(Reply, Issues);
  FLastVerdict := V;
  case V of
    gvPass: FStats.ReviewVerdict := 'pass';
    gvFail: FStats.ReviewVerdict := 'fail';
  else
    FStats.ReviewVerdict := 'unknown';
  end;
  LogInfo('guide: self-review verdict %s', [FStats.ReviewVerdict]);
  if (V = gvFail) and (FStats.RepairTurns < FCfg.MaxRepairs) then
  begin
    if Issues = '' then Issues := '(the reviewer gave no details)';
    Repair := RepairMessage(Issues);
    Inc(FStats.RepairTurns);
    Result := True;
  end;
end;

{ ==================================================================== }
{ process-wide totals                                                   }
{ ==================================================================== }

var
  GLock: TCriticalSection;
  GTotal: TGuideTurnStats;
  GTurns, GGateTurns, GEvidence, GUnmet, GNoChanges: Int64;
  GPass, GFail, GOther: Int64;

procedure GuideStatsAccumulate(const S: TGuideTurnStats);
var
  i, j: Integer;
begin
  if not S.Active then Exit;
  GLock.Enter;
  try
    Inc(GTurns);
    for i := 0 to High(S.Fires) do
      for j := 1 to S.Fires[i].Count do
        GuideBumpFire(GTotal, S.Fires[i].Id);
    Inc(GTotal.GateNudges, S.GateNudges);
    if S.GateNudges > 0 then Inc(GGateTurns);
    if S.GateOutcome = 'evidence' then Inc(GEvidence)
    else if S.GateOutcome = 'unmet' then Inc(GUnmet)
    else if S.GateOutcome = 'no_changes' then Inc(GNoChanges);
    Inc(GTotal.ReviewRuns, S.ReviewRuns);
    Inc(GTotal.RepairTurns, S.RepairTurns);
    Inc(GTotal.ReviewInputTokens, S.ReviewInputTokens);
    Inc(GTotal.ReviewOutputTokens, S.ReviewOutputTokens);
    if S.ReviewVerdict = 'pass' then Inc(GPass)
    else if S.ReviewVerdict = 'fail' then Inc(GFail)
    else if S.ReviewVerdict <> '' then Inc(GOther);
  finally
    GLock.Leave;
  end;
end;

function GuideStatsJSON: string;
var
  O, F, R: TJsonObject;
  i: Integer;
begin
  O := TJsonObject.Create;
  GLock.Enter;
  try
    O.PutInt('turns', GTurns);
    F := TJsonObject.Create;
    for i := 0 to High(GTotal.Fires) do
      F.PutInt(GTotal.Fires[i].Id, GTotal.Fires[i].Count);
    O.PutObject('rule_fires', F);
    O.PutInt('gate_nudges', GTotal.GateNudges);
    O.PutInt('gate_turns_fired', GGateTurns);
    O.PutInt('gate_evidence', GEvidence);
    O.PutInt('gate_unmet', GUnmet);
    O.PutInt('gate_no_changes', GNoChanges);
    R := TJsonObject.Create;
    R.PutInt('runs', GTotal.ReviewRuns);
    R.PutInt('pass', GPass);
    R.PutInt('fail', GFail);
    R.PutInt('other', GOther);
    R.PutInt('repair_turns', GTotal.RepairTurns);
    R.PutInt('input_tokens', GTotal.ReviewInputTokens);
    R.PutInt('output_tokens', GTotal.ReviewOutputTokens);
    O.PutObject('review', R);
    Result := O.ToJSON;
  finally
    GLock.Leave;
    O.Free;
  end;
end;

{ ==================================================================== }
{ the per-model turn log                                                }
{ ==================================================================== }

var
  GLogLock: TCriticalSection;

function GuideTurnLogPath(const WsDir: string): string;
begin
  Result := JoinPath(JoinPath(WsDir, 'guide'), 'turns.jsonl');
end;

procedure GuideLogTurn(const Path: string; NowUnix: Int64;
                       const Provider, Model: string; const S: TGuideTurnStats);
var
  O: TJsonObject;
  i, N: Integer;
  Line: UTF8String;
  St: TFileStream;
begin
  if (Path = '') or not S.Active then Exit;
  N := 0;
  for i := 0 to High(S.Fires) do Inc(N, S.Fires[i].Count);
  O := TJsonObject.Create;
  try
    O.PutInt('t', NowUnix);
    O.PutStr('provider', Provider);
    O.PutStr('model', Model);
    O.PutInt('fires', N);
    O.PutInt('gate_nudges', S.GateNudges);
    O.PutInt('review_runs', S.ReviewRuns);
    O.PutStr('review', S.ReviewVerdict);
    O.PutInt('review_tokens', S.ReviewInputTokens + S.ReviewOutputTokens);
    Line := UTF8String(O.ToJSON + #10);
  finally
    O.Free;
  end;
  GLogLock.Enter;
  try
    try
      ForceDirectories(ExtractFileDir(Path));
      if FileExists(Path) then
      begin
        St := TFileStream.Create(Path, fmOpenWrite or fmShareDenyWrite);
        St.Seek(0, soEnd);
      end
      else
        St := TFileStream.Create(Path, fmCreate);
      try
        St.WriteBuffer(Line[1], Length(Line));
      finally
        St.Free;
      end;
    except
      on E: Exception do
        LogWarn('guide: could not write the turn log %s: %s', [Path, E.Message]);
    end;
  finally
    GLogLock.Leave;
  end;
end;

function GuideUsageByModel(const Path: string; SinceUnix: Int64): TGuideModelUsageArray;
var
  L: TStringList;
  i, j, k: Integer;
  O: TJsonObject;
  Prov, Model: string;
  Fires, Nudges: Integer;
  Tmp: TGuideModelUsage;
begin
  SetLength(Result, 0);
  if not FileExists(Path) then Exit;
  L := TStringList.Create;
  try
    GLogLock.Enter;
    try
      try
        L.Text := ReadFileText(Path);
      except
        Exit;
      end;
    finally
      GLogLock.Leave;
    end;
    for i := 0 to L.Count - 1 do
    begin
      if Trim(L[i]) = '' then Continue;
      O := TJsonObject.Parse(L[i]);
      if O = nil then Continue;
      try
        if O.GetInt('t', 0) < SinceUnix then Continue;
        Prov := O.GetStr('provider', '');
        Model := O.GetStr('model', '');
        k := -1;
        for j := 0 to High(Result) do
          if (Result[j].Provider = Prov) and (Result[j].Model = Model) then
          begin
            k := j;
            Break;
          end;
        if k < 0 then
        begin
          SetLength(Result, Length(Result) + 1);
          k := High(Result);
          Result[k] := Default(TGuideModelUsage);
          Result[k].Provider := Prov;
          Result[k].Model := Model;
        end;
        Fires := O.GetInt('fires', 0);
        Nudges := O.GetInt('gate_nudges', 0);
        Inc(Result[k].Turns);
        Inc(Result[k].Fires, Fires);
        Inc(Result[k].GateNudges, Nudges);
        Inc(Result[k].ReviewRuns, O.GetInt('review_runs', 0));
        Inc(Result[k].ReviewTokens, O.GetInt('review_tokens', 0));
        if O.GetStr('review', '') = 'fail' then Inc(Result[k].ReviewFails);
        if (Fires > 0) or (Nudges > 0) or (O.GetStr('review', '') = 'fail') then
          Inc(Result[k].ActedTurns);
      finally
        O.Free;
      end;
    end;
  finally
    L.Free;
  end;
  { most turns first }
  for i := 1 to High(Result) do
  begin
    Tmp := Result[i];
    j := i - 1;
    while (j >= 0) and (Result[j].Turns < Tmp.Turns) do
    begin
      Result[j + 1] := Result[j];
      Dec(j);
    end;
    Result[j + 1] := Tmp;
  end;
end;

function GuideLogTrim(const Path: string; SinceUnix: Int64): Integer;
var
  L, Keep: TStringList;
  i: Integer;
  O: TJsonObject;
begin
  Result := 0;
  if not FileExists(Path) then Exit;
  L := TStringList.Create;
  Keep := TStringList.Create;
  GLogLock.Enter;
  try
    try
      L.Text := ReadFileText(Path);
      for i := 0 to L.Count - 1 do
      begin
        if Trim(L[i]) = '' then Continue;
        O := TJsonObject.Parse(L[i]);
        if O = nil then begin Inc(Result); Continue; end;
        try
          if O.GetInt('t', 0) < SinceUnix then Inc(Result)
          else Keep.Add(L[i]);
        finally
          O.Free;
        end;
      end;
      if Result > 0 then
      begin
        Keep.LineBreak := #10;
        WriteFileTextAtomic(Path, Keep.Text);
      end;
    except
      on E: Exception do
      begin
        LogWarn('guide: could not trim the turn log %s: %s', [Path, E.Message]);
        Result := 0;
      end;
    end;
  finally
    GLogLock.Leave;
    Keep.Free;
    L.Free;
  end;
end;

function GuideUsageLine(const U: TGuideModelUsage; out Idle: Boolean): string;
var
  Name: string;
begin
  Name := U.Model;
  if Name = '' then Name := '(default model)';
  if U.Provider <> '' then Name := Name + ' (' + U.Provider + ')';
  Idle := (U.Turns >= GuideIdleMinTurns) and (U.ActedTurns = 0);
  if Idle then
    Result := Format('%s: %d guided turns and the guide did nothing in any of them ' +
                     '(no rule fired, the gate never sent it back, none of its %d reviews failed). ' +
                     'It only cost %d review tokens here. To leave this model unguided: ' +
                     '"guide": {"enabled": "auto"} (local providers only), or list the ' +
                     'models it helps in "guide": {"models": [...]}.',
                     [Name, U.Turns, U.ReviewRuns, U.ReviewTokens])
  else
    Result := Format('%s: %d guided turns, the guide acted in %d (%d rule fires, ' +
                     '%d gate nudges, %d failed reviews); %d review tokens.',
                     [Name, U.Turns, U.ActedTurns, U.Fires, U.GateNudges,
                      U.ReviewFails, U.ReviewTokens]);
end;

procedure GuideStatsReset;
begin
  GLock.Enter;
  try
    SetLength(GTotal.Fires, 0);
    GTotal.GateNudges := 0;
    GTotal.ReviewRuns := 0;
    GTotal.RepairTurns := 0;
    GTotal.ReviewInputTokens := 0;
    GTotal.ReviewOutputTokens := 0;
    GTurns := 0; GGateTurns := 0; GEvidence := 0; GUnmet := 0; GNoChanges := 0;
    GPass := 0; GFail := 0; GOther := 0;
  finally
    GLock.Leave;
  end;
end;

initialization
  GLock := TCriticalSection.Create;
  GLogLock := TCriticalSection.Create;

finalization
  FreeAndNil(GLock);
  FreeAndNil(GLogLock);

end.
