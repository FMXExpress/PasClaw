(*
  PasClaw.Memory.Flush - save what matters before compaction drops it.

  Compaction replaces a conversation's older turns with a summary. The
  words stay in the transcript log (session_search / session_read reach
  them), but only from inside that conversation: a preference the user
  stated, a decision and its reason, a fact about the project -- none of
  it reaches the next conversation unless the model happened to write it
  down. OpenClaw closes that gap with a "memory flush" before each
  compaction; this is PasClaw's.

  Just before the summariser runs, one more call to the same model (the
  background model compaction uses), with no tools, is shown the turns
  about to be summarised and what is already saved, and asked for the
  durable facts in them -- one line each, or NO_REPLY. PasClaw, not the
  model, writes the answer: lines already in today's note or MEMORY.md
  are dropped, a line the injection scanner flags is dropped, and the
  rest is appended to today's daily note under a heading naming the
  conversation. Today's note is in the always-loaded tier for two days,
  and memory_search finds it after that.

  Never in the way of compaction: off by config (compaction.memory_flush,
  default on), for a loop with no conversation of its own, or in plan
  mode (the caller decides those), and any failure -- a refused call, an
  unwritable note -- is logged and compaction goes on.
*)
unit PasClaw.Memory.Flush;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Utils,
  PasClaw.Providers.Types,
  PasClaw.Providers.Intf;

const
  FlushNoReply      = 'NO_REPLY';
  MaxFlushLines     = 12;
  MaxFlushLineChars = 300;
  { How much of what is already saved goes into the prompt, from each of
    today's note and MEMORY.md: enough to recognise a repeat. }
  FlushSavedCapChars = 6000;

(* The instruction for the flush call: what to keep, what not to, the
   answer's shape, then what is already saved and the turns about to go. *)
function BuildFlushPrompt(const Saved, Transcript: string): string;

(* The lines of a flush answer: each "- " or "* " item, trimmed, at most
   MaxFlushLines of at most MaxFlushLineChars. None for NO_REPLY, an empty
   answer, or prose with no items. *)
function ParseFlushReply(const Reply: string): TStringArray;

(* Lines, less those whose text (case and spacing ignored) is already in
   Existing, and repeats among themselves. *)
function NewFlushLines(const Lines: TStringArray; const Existing: string): TStringArray;

(* The block appended to a daily note: a heading with the time and the
   conversation, then the lines as a list. *)
function FlushSection(const Tag: string; const Lines: TStringArray; When: TDateTime): string;

(* The flush itself, with the paths given: asks Provider/Model about
   Transcript, keeps the new lines, appends them to NotePath (creating it
   with the daily-note title when absent). MemoryMdPath is read only, to
   recognise repeats. The number of lines written; 0 when there was
   nothing new; -1 when the call or the write failed (logged). Never
   raises. *)
function FlushMemoryToNote(Provider: ILLMProvider; const Model, Transcript, Tag,
                           NotePath, MemoryMdPath: string;
                           const CallOptions: TChatOptions): Integer;

(* The flush as compaction runs it: off unless compaction.memory_flush is
   on; today's note and MEMORY.md of the active workspace. *)
function FlushMemoryForCompaction(Provider: ILLMProvider; const Model, Transcript,
                                  Tag: string; const CallOptions: TChatOptions): Integer;

implementation

uses
  SyncObjs,
  PasClaw.Logger,
  PasClaw.Config,
  PasClaw.Workspaces,
  PasClaw.Promptware;

var
  GNoteLock: TCriticalSection;

function BuildFlushPrompt(const Saved, Transcript: string): string;
begin
  Result :=
    'The older turns of this conversation below are about to be ' +
    'summarised and dropped from the context. Before they go, pick out ' +
    'what is worth remembering beyond this conversation:' + sLineBreak +
    '- what the user said about themselves and how they like to work;' + sLineBreak +
    '- decisions made, with the reason;' + sLineBreak +
    '- facts about the project, its setup and its conventions;' + sLineBreak +
    '- anything the user asked to be remembered.' + sLineBreak +
    'Leave out: the task''s step-by-step progress, anything only true for ' +
    'this conversation, secrets (keys, tokens, passwords), and anything ' +
    'already in the saved notes below.' + sLineBreak + sLineBreak +
    'Answer with one short line per item, each starting with "- " and ' +
    'readable with no other context. If nothing qualifies, answer exactly ' +
    FlushNoReply + '.';
  if Trim(Saved) <> '' then
    Result := Result + sLineBreak + sLineBreak +
      '--- already saved ---' + sLineBreak + sLineBreak + Trim(Saved);
  Result := Result + sLineBreak + sLineBreak +
    '--- turns about to be dropped ---' + sLineBreak + sLineBreak +
    Trim(Transcript);
end;

function ParseFlushReply(const Reply: string): TStringArray;
var
  L: TStringList;
  i: Integer;
  S: string;
begin
  SetLength(Result, 0);
  if (Trim(Reply) = '') or SameText(Trim(Reply), FlushNoReply) then Exit;
  L := TStringList.Create;
  try
    L.Text := Reply;
    for i := 0 to L.Count - 1 do
    begin
      S := Trim(L[i]);
      if (Length(S) < 3) or not ((Copy(S, 1, 2) = '- ') or (Copy(S, 1, 2) = '* ')) then
        Continue;
      S := Trim(Copy(S, 3, MaxInt));
      if (S = '') or SameText(S, FlushNoReply) then Continue;
      if Length(S) > MaxFlushLineChars then
        S := Trim(Copy(S, 1, MaxFlushLineChars - 3)) + '...';
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := S;
      if Length(Result) >= MaxFlushLines then Break;
    end;
  finally
    L.Free;
  end;
end;

{ Lower-cased, list markers gone, every run of whitespace one space. }
function Normal(const S: string): string;
var
  i: Integer;
  Prev: Boolean;
  T: string;
begin
  T := LowerCase(Trim(S));
  if (Copy(T, 1, 2) = '- ') or (Copy(T, 1, 2) = '* ') then T := Trim(Copy(T, 3, MaxInt));
  Result := '';
  Prev := False;
  for i := 1 to Length(T) do
    if T[i] <= ' ' then
    begin
      if not Prev then Result := Result + ' ';
      Prev := True;
    end
    else
    begin
      Result := Result + T[i];
      Prev := False;
    end;
  Result := Trim(Result);
end;

function NewFlushLines(const Lines: TStringArray; const Existing: string): TStringArray;
var
  Seen: TStringList;
  Have: string;
  i: Integer;
  N: string;
begin
  SetLength(Result, 0);
  Have := Normal(StringReplace(StringReplace(Existing, #13, ' ', [rfReplaceAll]),
                               #10, ' ', [rfReplaceAll]));
  Seen := TStringList.Create;
  try
    Seen.Sorted := True;
    Seen.Duplicates := dupIgnore;
    for i := 0 to High(Lines) do
    begin
      N := Normal(Lines[i]);
      if N = '' then Continue;
      if Pos(N, Have) > 0 then Continue;       { already saved }
      if Seen.IndexOf(N) >= 0 then Continue;   { said twice in this answer }
      Seen.Add(N);
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := Lines[i];
    end;
  finally
    Seen.Free;
  end;
end;

function FlushSection(const Tag: string; const Lines: TStringArray; When: TDateTime): string;
var
  i: Integer;
begin
  Result := sLineBreak + '## Saved before compaction (' +
            FormatDateTime('hh:nn', When);
  if Tag <> '' then Result := Result + ', conversation ' + Tag;
  Result := Result + ')' + sLineBreak + sLineBreak;
  for i := 0 to High(Lines) do
    Result := Result + '- ' + Lines[i] + sLineBreak;
end;

{ Path's text, at most Cap characters (its end when Tail). '' when there
  is no such file. A file that is there and cannot be read raises when
  Strict -- today's note, which a flush appends to, must not pass for empty
  (Codex P2, PR #671) -- and reads as '' otherwise (MEMORY.md, read only to
  spot repeats). }
function ReadCapped(const Path: string; Cap: Integer; Tail, Strict: Boolean): string;
begin
  Result := '';
  if (Path = '') or not FileExists(Path) then Exit;
  try
    Result := ReadFileText(Path);
  except
    if Strict then raise;
    Result := '';
  end;
  if Length(Result) > Cap then
    if Tail then Result := Copy(Result, Length(Result) - Cap + 1, Cap)
            else Result := Copy(Result, 1, Cap);
end;

{ Text added at the end of Path, which is created when absent. Never a
  rewrite: what the note held stays byte for byte whatever was read. }
procedure AppendText(const Path, Text: string);
var
  F: TFileStream;
  Bytes: TBytes;
  Tagged: string;
begin
  if not FileExists(Path) then
  begin
    WriteFileText(Path, Text);
    Exit;
  end;
  Tagged := Text;
  TagUTF8(Tagged);
  Bytes := TEncoding.UTF8.GetBytes(Tagged);
  F := TFileStream.Create(Path, fmOpenReadWrite or fmShareDenyWrite);
  try
    F.Seek(Int64(0), soEnd);
    if Length(Bytes) > 0 then F.WriteBuffer(Bytes[0], Length(Bytes));
  finally
    F.Free;
  end;
end;

function FlushMemoryToNote(Provider: ILLMProvider; const Model, Transcript, Tag,
                           NotePath, MemoryMdPath: string;
                           const CallOptions: TChatOptions): Integer;
var
  OneCall: array of TMessage;
  NoTools: array of TToolDefinition;
  Opts: TChatOptions;
  Resp: TLLMResponse;
  Note, MemoryMd, Saved, RuleId: string;
  Lines, Fresh, Clean: TStringArray;
  i: Integer;
begin
  Result := -1;
  try
    if (Provider = nil) or (Trim(Transcript) = '') or (NotePath = '') then Exit(0);
    { The note's newest part and MEMORY.md's head: what a repeat would repeat. }
    Note := ReadCapped(NotePath, FlushSavedCapChars, True, True);
    MemoryMd := ReadCapped(MemoryMdPath, FlushSavedCapChars, False, False);
    Saved := Trim(MemoryMd);
    if Trim(Note) <> '' then
    begin
      if Saved <> '' then Saved := Saved + sLineBreak + sLineBreak;
      Saved := Saved + Trim(Note);
    end;

    SetLength(OneCall, 1);
    OneCall[0] := MakeMessage(mrUser, BuildFlushPrompt(Saved, Transcript));
    SetLength(NoTools, 0);
    Opts := CallOptions;
    Opts.DisableServerTools := True;   { the user's content is no search query }
    Opts.SystemPrompt := '';
    Opts.ToolChoice := '';
    if Opts.MaxTokens <= 0 then Opts.MaxTokens := 800;
    Resp := Provider.Chat(OneCall, NoTools, Model, Opts);
    if (Resp.FinishReason = 'error') or
       ((Resp.StatusCode <> 0) and ((Resp.StatusCode < 200) or (Resp.StatusCode >= 300))) then
    begin
      LogWarn('memory flush: the call failed (status %d) -- compacting without it',
              [Resp.StatusCode]);
      Exit(-1);
    end;

    Lines := ParseFlushReply(Resp.Content);
    { Re-read: a turn in another conversation may have saved since. }
    GNoteLock.Enter;
    try
      Note := ReadCapped(NotePath, MaxInt, True, True);
      Fresh := NewFlushLines(Lines, MemoryMd + sLineBreak + Note);
      SetLength(Clean, 0);
      for i := 0 to High(Fresh) do
        if ScanPromptware(Fresh[i], RuleId) then
          LogWarn('memory flush: dropped a line the injection scanner flagged (%s)', [RuleId])
        else
        begin
          SetLength(Clean, Length(Clean) + 1);
          Clean[High(Clean)] := Fresh[i];
        end;
      if Length(Clean) = 0 then
      begin
        LogDebug('memory flush: nothing new to save', []);
        Exit(0);
      end;
      EnsureDir(ExtractFilePath(NotePath));
      if FileExists(NotePath) then
        AppendText(NotePath, FlushSection(Tag, Clean, Now))
      else
        AppendText(NotePath, '# Daily memory ' +
                   ChangeFileExt(ExtractFileName(NotePath), '') + sLineBreak +
                   FlushSection(Tag, Clean, Now));
    finally
      GNoteLock.Leave;
    end;
    LogInfo('memory flush: saved %d line(s) to %s before compacting',
            [Length(Clean), NotePath]);
    Result := Length(Clean);
  except
    on E: Exception do
    begin
      LogWarn('memory flush: %s: %s -- compacting without it', [E.ClassName, E.Message]);
      Result := -1;
    end;
  end;
end;

function FlushMemoryForCompaction(Provider: ILLMProvider; const Model, Transcript,
                                  Tag: string; const CallOptions: TChatOptions): Integer;
var
  Cfg: TConfig;
  On_: Boolean;
  Dir: string;
begin
  Result := 0;
  try
    Cfg := LoadEffectiveConfig;
    try
      On_ := Cfg.Compaction.MemoryFlush;
    finally
      Cfg.Free;
    end;
  except
    On_ := False;
  end;
  if not On_ then Exit;
  Dir := JoinPath(GetHome, ActiveWorkspaceName + '/memory');
  Result := FlushMemoryToNote(Provider, Model, Transcript, Tag,
              JoinPath(Dir, FormatDateTime('yyyy"-"mm"-"dd', Now) + '.md'),
              JoinPath(Dir, 'MEMORY.md'), CallOptions);
end;

initialization
  GNoteLock := TCriticalSection.Create;

finalization
  GNoteLock.Free;

end.
