(*
  PasClaw.Suite.Notes - notes as markdown files the agent can read.

  The Notes app used to keep its notes in the per-app state store, which
  works and is invisible. Nothing else could see them: not memory_search,
  not the agent, not grep. A notes app whose notes the assistant cannot read
  is a text box.

  So notes live here instead:

    <workspace>/memory/notes/<slug>.md

  under the memory directory, which is what the memory index already walks.
  Writing a note is therefore the cheapest possible way to tell PasClaw
  something durable -- no tool call, no distillation pass, just a file in
  the place the agent already looks. That is the whole design, and it is why
  this is worth a unit rather than a state key.

  A note is a markdown file with its title on the first line as an H1. No
  front matter, no sidecar index: the file IS the record, so a note you drop
  in with an editor shows up in the app, and a note the app writes is a file
  you can read with `cat`.

  The app names a note it makes with a slug ([a-z0-9-]), and that is the
  only kind of name that can make a file. A file somebody else put here --
  "Gift list.md" from an editor, a note the agent wrote with a file tool --
  keeps its own name: it is listed, read, saved and deleted under it, and
  a name that is not a slug only ever means a file already in this
  directory (ExistingNoteFile compares it with the directory's entries; no
  path is built from it).
*)
unit PasClaw.Suite.Notes;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  TNoteInfo = record
    Name:     string;   { the filename without .md: a slug for a note the app made }
    Title:    string;   { the H1 it opens with, or the name if it has none }
    Body:     string;
    Modified: string;   { ISO-ish, for ordering in the UI }
  end;
  TNoteInfoArray = array of TNoteInfo;

{ The directory notes live in. Created on demand. }
function NotesDir: string;

{ Every note in the active workspace, newest first. }
function ListNotes: TNoteInfoArray;

{ Read one. False when there is no such note. }
function GetNote(const Name: string; out Note: TNoteInfo): Boolean;

(* Write one. Pass an empty Name to create: a slug is derived from the
   title. Returns the slug actually written, or '' with Err set.

   Title and Body are UNTRUSTED -- they come from a text box in a sandboxed
   app, and on the model's side from whatever the agent was reading. The
   slug is the only part that becomes a filename, so SlugForNote is the one
   function in this unit that has to be right. *)
function SaveNote(const Name, Title, Body: string; out Err: string): string;

{ Remove one. Missing is not an error -- deleting a note twice is fine. }
function DeleteNote(const Name: string; out Err: string): Boolean;

(* Filename-safe slug for a title: lowercase, alphanumerics and dashes
   only, bounded length, never empty, never a traversal. Exposed for tests
   because it is the containment boundary. *)
function SlugForNote(const Title: string): string;

implementation

uses
  PasClaw.Utils,
  PasClaw.Logger,
  PasClaw.Workspaces;

const
  MaxSlug  = 60;
  MaxFileName = 200;   { a note file somebody else named -- see IsPlainNoteName }
  MaxNotes = 500;   { a listing, not an archive -- see ListNotes }

function NotesDir: string;
begin
  Result := JoinPath(WorkspaceSubdir('memory'), 'notes');
end;

function SlugForNote(const Title: string): string;
var
  I: Integer;
  C: Char;
  Last: Char;
begin
  Result := '';
  Last := '-';
  for I := 1 to Length(Title) do
  begin
    C := Title[I];
    if CharInSet(C, ['A'..'Z']) then C := Chr(Ord(C) + 32);
    if CharInSet(C, ['a'..'z', '0'..'9']) then
    begin
      Result := Result + C;
      Last := C;
    end
    else if (Last <> '-') and (Length(Result) > 0) then
    begin
      Result := Result + '-';
      Last := '-';
    end;
    if Length(Result) >= MaxSlug then Break;
  end;

  while (Result <> '') and (Result[Length(Result)] = '-') do
    SetLength(Result, Length(Result) - 1);

  { A title of nothing but punctuation, or an empty one, must still produce
    a usable filename rather than '' -- which would resolve to the notes
    directory itself. }
  if Result = '' then
    Result := 'note-' + FormatDateTime('yyyymmdd-hhnnss', Now);
end;

(* Resolve a slug to a path, or '' if it is not a plain slug.

   This is deliberately a WHITELIST rather than a traversal blacklist: the
   only thing that can name a NEW file here is [a-z0-9-], so '..', absolute
   paths, backslashes, NUL and every encoding of them fail by not being in
   the alphabet. There is nothing to escape.

   Any other name resolves only to a file that is already in the notes
   directory under exactly that name. Before this a note whose file was not
   named with a slug -- "Gift list.md", "Lisbon ideas.md", anything written
   by hand or by the agent -- was skipped by the listing, and the Notes app
   opened on an empty list beside a directory full of notes. *)
function IsNoteSlug(const Name: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (Name = '') or (Length(Name) > MaxSlug) then Exit;
  for I := 1 to Length(Name) do
    if not CharInSet(Name[I], ['a'..'z', '0'..'9', '-']) then Exit;
  Result := True;
end;

(* Could Name be the name of one file in a directory? Nothing that separates
   path parts or names a drive, no control characters, not a dot file, and
   no trailing space or dot (Windows drops those, so two names would mean
   one file). This is not what keeps a name inside the notes directory --
   ExistingNoteFile is -- it only says which of the directory's files are
   offered as notes. *)
function IsPlainNoteName(const Name: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (Name = '') or (Length(Name) > MaxFileName) then Exit;
  if (Name[1] = '.') or (Name[1] = ' ') then Exit;
  if (Name[Length(Name)] = '.') or (Name[Length(Name)] = ' ') then Exit;
  for I := 1 to Length(Name) do
    if (Ord(Name[I]) < 32) or (Ord(Name[I]) = 127) or
       CharInSet(Name[I], ['/', '\', ':', '*', '?', '"', '<', '>', '|']) then Exit;
  Result := True;
end;

(* The .md file in the notes directory whose name, less .md, is exactly
   Name -- or '' when there is none. The path returned is made from the
   directory's own entry, never from Name, so whatever Name holds it can
   only pick a file that is already here. *)
function ExistingNoteFile(const Name: string): string;
var
  Rec: TSearchRec;
  Dir: string;
begin
  Result := '';
  if not IsPlainNoteName(Name) then Exit;
  Dir := NotesDir;
  if not DirectoryExists(Dir) then Exit;
  if FindFirst(JoinPath(Dir, '*.md'), faAnyFile, Rec) = 0 then
  try
    repeat
      if (Rec.Attr and faDirectory) <> 0 then Continue;
      if not SameText(ExtractFileExt(Rec.Name), '.md') then Continue;
      if ChangeFileExt(Rec.Name, '') = Name then
      begin
        Result := JoinPath(Dir, Rec.Name);
        Break;
      end;
    until FindNext(Rec) <> 0;
  finally
    FindClose(Rec);
  end;
end;

function PathForNote(const Name: string): string;
begin
  if IsNoteSlug(Name) then
    Result := JoinPath(NotesDir, Name + '.md')
  else
    { not a slug: a file that is already here under that name, or nothing }
    Result := ExistingNoteFile(Name);
end;

(* The title is the H1 the note opens with; markdown already says so, and it
   means a note written by hand in an editor gets the same title the app
   would give it. A note that opens with anything else is called by its
   name: its first line is part of what it says, and taken as the title it
   came back as a "# ..." heading above itself on the next save. *)
function TitleOf(const Body, Fallback: string): string;
var
  L: TStringList;
  I: Integer;
  S: string;
begin
  Result := '';
  L := TStringList.Create;
  try
    L.Text := Body;
    for I := 0 to L.Count - 1 do
    begin
      S := Trim(L[I]);
      if S = '' then Continue;
      if Copy(S, 1, 2) = '# ' then Result := Trim(Copy(S, 3, MaxInt));
      Break;
    end;
  finally
    L.Free;
  end;
  if Result = '' then Result := Fallback;
  if Length(Result) > 120 then Result := Copy(Result, 1, 117) + '...';
end;

function ListNotes: TNoteInfoArray;
var
  Rec: TSearchRec;
  Dir, Slug: string;
  N: Integer;
  Tmp: TNoteInfo;
  I, J: Integer;
  Swap: TNoteInfo;
begin
  SetLength(Result, 0);
  Dir := NotesDir;
  if not DirectoryExists(Dir) then Exit;
  N := 0;
  if FindFirst(JoinPath(Dir, '*.md'), faAnyFile, Rec) = 0 then
  try
    repeat
      if (Rec.Attr and faDirectory) <> 0 then Continue;
      if not SameText(ExtractFileExt(Rec.Name), '.md') then Continue;
      Slug := ChangeFileExt(Rec.Name, '');
      { A slug or not: a markdown file here is a note, whoever named it. }
      if not IsPlainNoteName(Slug) then Continue;
      Tmp.Name     := Slug;
      Tmp.Body     := ReadFileText(JoinPath(Dir, Rec.Name));
      Tmp.Title    := TitleOf(Tmp.Body, Slug);
      Tmp.Modified := FormatDateTime('yyyy-mm-dd hh:nn',
                        SearchRecDateTime(Rec));
      SetLength(Result, N + 1);
      Result[N] := Tmp;
      Inc(N);
      { A listing is a UI, not an archive. Past this many the app is
        unusable anyway and the agent should be searching, not scrolling. }
      if N >= MaxNotes then Break;
    until FindNext(Rec) <> 0;
  finally
    FindClose(Rec);
  end;

  { Newest first. Insertion sort: N is small and bounded above. }
  for I := 1 to High(Result) do
  begin
    J := I;
    while (J > 0) and (Result[J - 1].Modified < Result[J].Modified) do
    begin
      Swap := Result[J - 1];
      Result[J - 1] := Result[J];
      Result[J] := Swap;
      Dec(J);
    end;
  end;
end;

function GetNote(const Name: string; out Note: TNoteInfo): Boolean;
var
  Path: string;
  Modified: TDateTime;
begin
  Result := False;
  Path := PathForNote(Name);
  if (Path = '') or not FileExists(Path) or not FileAge(Path, Modified) then Exit;
  Note.Name     := Name;
  Note.Body     := ReadFileText(Path);
  Note.Title    := TitleOf(Note.Body, Name);
  Note.Modified := FormatDateTime('yyyy-mm-dd hh:nn', Modified);
  Result := True;
end;

function SaveNote(const Name, Title, Body: string; out Err: string): string;
var
  Slug, Path, Text_, T: string;
begin
  Result := '';
  Err := '';
  T := Trim(Title);

  Slug := Trim(Name);
  if Slug = '' then
    Slug := SlugForNote(T);

  Path := PathForNote(Slug);
  if Path = '' then
  begin
    Err := 'bad note name';
    Exit;
  end;

  if not EnsureDir(NotesDir) then
  begin
    Err := 'could not create ' + NotesDir;
    Exit;
  end;

  { Store the title as the H1 so the file is self-describing -- and so the
    memory index, which reads these as plain markdown, sees a heading. }
  Text_ := Body;
  { A title that is only the note's name is the stand-in TitleOf gives a
    note with no heading: nobody wrote it, so it is not written in. }
  if (T <> '') and (T <> Slug) then
  begin
    if Copy(TrimLeft(Text_), 1, 2) = '# ' then
      { the body already carries its own heading; don't stack a second one }
    else
      Text_ := '# ' + T + sLineBreak + sLineBreak + Text_;
  end;

  try
    WriteFileText(Path, Text_);
  except
    on E: Exception do
    begin
      Err := 'could not write ' + Path + ': ' + E.Message;
      Exit;
    end;
  end;
  LogInfo('notes: wrote %s', [Slug]);
  Result := Slug;
end;

function DeleteNote(const Name: string; out Err: string): Boolean;
var
  Path: string;
begin
  Err := '';
  Path := PathForNote(Name);
  if Path = '' then
  begin
    { a name a file here could have had, and no such file: already gone }
    if IsPlainNoteName(Name) then Exit(True);
    Err := 'bad note name';
    Exit(False);
  end;
  { Already gone is the state the caller wanted. }
  if not FileExists(Path) then Exit(True);
  Result := DeleteFile(Path);
  if not Result then Err := 'could not delete ' + Path
  else LogInfo('notes: deleted %s', [Name]);
end;

end.
