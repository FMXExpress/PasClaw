(*
  PasClaw.Session.ChatImages - removing saved chat pictures nothing uses.

  A picture sent to the gateway's OpenAI routes is saved once, as
  <home>/chat-images/img-<sha-256>.<ext> (PasClaw.Providers.MessageImage),
  and the messages that carry it name that file. Nothing else removes
  those files, so the maintenance pass does (PasClaw.Maintain), with
  SweepChatImages:

    - A picture that ANY saved conversation names is kept, however old
      the conversation or the picture. "Names" is read from the raw text
      of every file in every workspace's sessions directory, recursively:
      the live <id>.json, the <id>.orig.json copy and the <id>.log.jsonl
      transcript (so a turn compaction or pruning took out of the live
      file still keeps its picture), subagent conversations, the gateway's
      endpoint buckets -- whatever the format, any "img-<64 hex>" in it
      counts. Conversations last a long time here; age is never a reason
      to drop a picture one of them refers to.
    - Only a picture nothing names, older than GraceDays (default 1, so a
      request still in flight keeps the picture it just saved), goes.
    - If any of those files cannot be read, or a .json / .jsonl among them
      does not parse (half-written, damaged), NOTHING is removed that run:
      a file that cannot be read might be the one that names a picture.
      Likewise when the pictures directory has files but no sessions
      directory is found at all.
    - Only regular files named img-<64 lower-case hex>.<png|jpg|gif|webp>
      directly in <home>/chat-images are candidates. A link (file or
      directory) is never followed or removed, a subdirectory is not
      entered, and any other name is left alone.
*)
unit PasClaw.Session.ChatImages;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

const
  ChatImagesDirName      = 'chat-images';
  DefaultChatImagesDays  = 1;

type
  TChatImageSweep = record
    Candidates:   Integer;   { img-*.ext files found in the directory }
    Referenced:   Integer;   { of those, named by some conversation: kept }
    TooNew:       Integer;   { unreferenced but within the grace period: kept }
    Removed:      Integer;   { removed (a dry run: would be) }
    BytesRemoved: Int64;
    FilesRead:    Integer;   { conversation files read for references }
    Aborted:      Boolean;   { nothing removed: Reason says why }
    Reason:       string;
  end;

(* Every sessions directory under Home: <home>/<workspace>/sessions for
   each workspace directory there (workspace, workspace2, ...). *)
function ChatImageSessionDirs(const Home: string): TArray<string>;

(* The sweep over <Home>/chat-images, with the references read from every
   file under SessionDirs (ChatImageSessionDirs(Home) for the real pass).
   GraceDays < 1 is 1. NowUnix is the clock, as DefaultMaintainOptions
   gives it (DateTimeToUnix of local time). DryRun counts what would go
   and removes nothing. *)
function SweepChatImages(const Home: string; const SessionDirs: array of string;
                         GraceDays: Integer; NowUnix: Int64;
                         DryRun: Boolean): TChatImageSweep;

{ Is Name one SaveMessageImage gives: img-<64 hex>.<png|jpg|gif|webp>? }
function IsChatImageName(const Name: string): Boolean;

implementation

uses
  DateUtils,
  {$IFDEF FPC}{$IFDEF UNIX}BaseUnix,{$ENDIF}{$ENDIF}
  PasClaw.JSON,
  PasClaw.Utils,         { JoinPath }
  PasClaw.Workspaces;    { IsWorkspaceName }

function IsHexLower(C: Char): Boolean; inline;
begin
  Result := CharInSet(C, ['0'..'9', 'a'..'f']);
end;

function IsChatImageName(const Name: string): Boolean;
var
  Ext: string;
  i: Integer;
begin
  Result := False;
  if (Length(Name) < 4 + 64 + 4) or (Copy(Name, 1, 4) <> 'img-') then Exit;
  for i := 5 to 4 + 64 do
    if not IsHexLower(Name[i]) then Exit;
  Ext := Copy(Name, 4 + 64 + 1, MaxInt);
  Result := (Ext = '.png') or (Ext = '.jpg') or (Ext = '.gif') or (Ext = '.webp');
end;

const
  { faSymLink, spelled out: Delphi marks the constant platform-specific }
  LinkAttr = $00000400;

{ A link, not followed: on Unix by lstat, elsewhere by the attribute. }
function IsLink(const Path: string; Attr: Integer): Boolean;
{$IFDEF FPC}{$IFDEF UNIX}
var
  St: Stat;
{$ENDIF}{$ENDIF}
begin
  Result := (Attr and LinkAttr) <> 0;
  {$IFDEF FPC}{$IFDEF UNIX}
  if not Result then
    Result := (fpLStat(Path, St) <> 0) or fpS_ISLNK(St.st_mode);
  {$ENDIF}{$ENDIF}
end;

function ChatImageSessionDirs(const Home: string): TArray<string>;
var
  SR: TSearchRec;
  D: string;
begin
  Result := nil;
  if FindFirst(JoinPath(Home, '*'), faDirectory, SR) = 0 then
  try
    repeat
      if (SR.Name = '.') or (SR.Name = '..') then Continue;
      if (SR.Attr and faDirectory) = 0 then Continue;
      if not IsWorkspaceName(SR.Name) then Continue;
      D := JoinPath(JoinPath(Home, SR.Name), 'sessions');
      if DirectoryExists(D) then
      begin
        SetLength(Result, Length(Result) + 1);
        Result[High(Result)] := D;
      end;
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
end;

{ Every "img-<64 hex>" in B, as the 64 hex characters, into Refs. }
procedure CollectRefs(const B: TBytes; Refs: TStringList);
var
  i, j, N: Integer;
  OK: Boolean;
  H: string;
begin
  N := Length(B);
  i := 0;
  while i + 4 + 64 <= N do
  begin
    if (B[i] = Ord('i')) and (B[i + 1] = Ord('m')) and (B[i + 2] = Ord('g')) and
       (B[i + 3] = Ord('-')) then
    begin
      OK := True;
      for j := i + 4 to i + 4 + 63 do
        if not (((B[j] >= Ord('0')) and (B[j] <= Ord('9'))) or
                ((B[j] >= Ord('a')) and (B[j] <= Ord('f')))) then
        begin
          OK := False;
          Break;
        end;
      if OK then
      begin
        SetLength(H, 64);
        for j := 0 to 63 do H[j + 1] := Char(B[i + 4 + j]);
        Refs.Add(H);
        Inc(i, 4 + 64);
        Continue;
      end;
    end;
    Inc(i);
  end;
end;

function ReadAll(const Path: string; out B: TBytes): Boolean;
var
  F: TFileStream;
begin
  Result := False;
  SetLength(B, 0);
  try
    F := TFileStream.Create(Path, fmOpenRead or fmShareDenyNone);
    try
      SetLength(B, F.Size);
      if F.Size > 0 then F.ReadBuffer(B[0], F.Size);
    finally
      F.Free;
    end;
    Result := True;
  except
    SetLength(B, 0);
  end;
end;

{ Does Text parse as one JSON object or array? }
function ParsesAsJSON(const Text: string): Boolean;
var
  O: TJsonObject;
  A: TJsonArray;
begin
  Result := False;
  try
    O := TJsonObject.Parse(Text);
    if O <> nil then
    begin
      O.Free;
      Exit(True);
    end;
  except
    { not an object: try an array }
  end;
  try
    A := TJsonArray.Parse(Text);
    if A <> nil then
    begin
      A.Free;
      Result := True;
    end;
  except
    Result := False;
  end;
end;

(* A .json file must parse whole, a .jsonl file line by line (blank
   lines aside). Other files are only read. *)
function WellFormed(const Path: string; const B: TBytes): Boolean;
var
  Text, Line: string;
  L: TStringList;
  i: Integer;
  Lower: string;
begin
  Result := True;
  Lower := LowerCase(Path);
  if (Copy(Lower, Length(Lower) - 4, 5) <> '.json') and
     (Copy(Lower, Length(Lower) - 5, 6) <> '.jsonl') then Exit;
  try
    Text := TEncoding.UTF8.GetString(B);
  except
    Exit(False);
  end;
  if Copy(Lower, Length(Lower) - 5, 6) = '.jsonl' then
  begin
    L := TStringList.Create;
    try
      L.Text := Text;
      for i := 0 to L.Count - 1 do
      begin
        Line := Trim(L[i]);
        if Line = '' then Continue;
        if not ParsesAsJSON(Line) then Exit(False);
      end;
    finally
      L.Free;
    end;
  end
  else
    Result := ParsesAsJSON(Text);
end;

(* Read every file under Dir (recursively, links not followed) for
   references. False with Why on the first that cannot be read or is
   not well formed. *)
function ScanDir(const Dir: string; Refs: TStringList; var FilesRead: Integer;
                 out Why: string): Boolean;
var
  SR: TSearchRec;
  P: string;
  B: TBytes;
begin
  Result := True;
  Why := '';
  if FindFirst(JoinPath(Dir, '*'), faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Name = '.') or (SR.Name = '..') then Continue;
      P := JoinPath(Dir, SR.Name);
      if IsLink(P, SR.Attr) then Continue;
      if (SR.Attr and faDirectory) <> 0 then
      begin
        if not ScanDir(P, Refs, FilesRead, Why) then Exit(False);
        Continue;
      end;
      if not ReadAll(P, B) then
      begin
        Why := 'could not read ' + P;
        Exit(False);
      end;
      if not WellFormed(P, B) then
      begin
        Why := 'not well-formed JSON: ' + P;
        Exit(False);
      end;
      Inc(FilesRead);
      CollectRefs(B, Refs);
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
end;

function SweepChatImages(const Home: string; const SessionDirs: array of string;
                         GraceDays: Integer; NowUnix: Int64;
                         DryRun: Boolean): TChatImageSweep;
type
  TCand = record
    Path: string;
    Hash: string;
    Size: Int64;
    Age:  TDateTime;
  end;
var
  ImgDir, Why, P: string;
  Refs: TStringList;
  SR: TSearchRec;
  Cands: array of TCand;
  i, Found: Integer;
  DT, Cutoff: TDateTime;
begin
  Result := Default(TChatImageSweep);
  if GraceDays < 1 then GraceDays := 1;
  ImgDir := JoinPath(Home, ChatImagesDirName);
  if not DirectoryExists(ImgDir) then Exit;

  { the candidates first: with none, nothing needs reading }
  Cands := nil;
  if FindFirst(JoinPath(ImgDir, '*'), faAnyFile, SR) = 0 then
  try
    repeat
      if (SR.Attr and faDirectory) <> 0 then Continue;
      if not IsChatImageName(SR.Name) then Continue;
      P := JoinPath(ImgDir, SR.Name);
      if IsLink(P, SR.Attr) then Continue;
      if not FileAge(P, DT, False) then Continue;
      SetLength(Cands, Length(Cands) + 1);
      Cands[High(Cands)].Path := P;
      Cands[High(Cands)].Hash := Copy(SR.Name, 5, 64);
      Cands[High(Cands)].Size := SR.Size;
      Cands[High(Cands)].Age  := DT;
    until FindNext(SR) <> 0;
  finally
    FindClose(SR);
  end;
  Result.Candidates := Length(Cands);
  if Length(Cands) = 0 then Exit;

  Found := 0;
  for i := 0 to High(SessionDirs) do
    if DirectoryExists(SessionDirs[i]) then Inc(Found);
  if Found = 0 then
  begin
    Result.Aborted := True;
    Result.Reason := 'no sessions directory found';
    Exit;
  end;

  Refs := TStringList.Create;
  try
    Refs.Sorted := True;
    Refs.Duplicates := dupIgnore;
    for i := 0 to High(SessionDirs) do
      if DirectoryExists(SessionDirs[i]) then
        if not ScanDir(SessionDirs[i], Refs, Result.FilesRead, Why) then
        begin
          Result.Aborted := True;
          Result.Reason := Why;
          Exit;
        end;

    { file times are local; the cutoff is NowUnix less the grace period }
    Cutoff := UnixToDateTime(NowUnix - Int64(GraceDays) * 86400, False);
    for i := 0 to High(Cands) do
    begin
      if Refs.IndexOf(Cands[i].Hash) >= 0 then
      begin
        Inc(Result.Referenced);
        Continue;
      end;
      if Cands[i].Age > Cutoff then
      begin
        Inc(Result.TooNew);
        Continue;
      end;
      if DryRun or DeleteFile(Cands[i].Path) then
      begin
        Inc(Result.Removed);
        Inc(Result.BytesRemoved, Cands[i].Size);
      end;
    end;
  finally
    Refs.Free;
  end;
end;

end.
