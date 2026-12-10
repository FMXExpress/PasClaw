unit PasClaw.SqliteLib;

(*
  PasClaw.SqliteLib - which SQLite library the FPC build loads.

  FPC's sqlite3dyn (under sqldb's TSQLite3Connection: the memory index,
  the facts store, the knowledgebase, session search, the db tools)
  loads 'libsqlite3.so' -- the name without a version, which on Linux
  only the SQLite *development* package installs (libsqlite3-dev,
  sqlite-devel). The library itself comes in the runtime package
  (libsqlite3-0, sqlite-libs), as libsqlite3.so.0, and that is all most
  machines have: on them every SQLite feature failed with "Can not load
  SQLite client library libsqlite3.so" (issue #702; the Docker image's
  runtime stage installs only libsqlite3-0 too).

  Before any of those units opens a database, this unit's initialization
  looks for a library that loads -- PASCLAW_SQLITE_LIB when it is set,
  then libsqlite3.so, then libsqlite3.so.0 (and on macOS the system's
  libsqlite3.dylib) -- and makes it sqlite3dyn's default. Nothing to
  install beyond the runtime package. When none loads, the default is
  left alone and the open fails as before, its message saying what to
  install (PasClaw.Utils.SqliteInstallHint, via SqliteOpenFailureReason).

  FPC on unix only. Windows FPC loads sqlite3.dll, as before; the Delphi
  builds use FireDAC (statically linked, or its own loader on Linux64)
  and never see this unit. LocalVector.Sqlite3 (sqlite-vec's loader)
  already tries libsqlite3.so.0 first on its own.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

type
  TSqliteLibNames = array of string;

(* The names tried, in order, on this platform: PASCLAW_SQLITE_LIB first
   when set, then the platform's names. *)
function SqliteLibraryCandidates: TSqliteLibNames;

(* The first of Names that loads (and is unloaded again: sqlite3dyn
   loads it for real at the first open); '' when none does. *)
function PickSqliteLibrary(const Names: array of string): string;

(* What this unit's initialization chose for sqlite3dyn; '' when nothing
   loaded (or on a build where it does not choose). *)
function ChosenSqliteLibrary: string;

implementation

uses
  SysUtils
  {$IF DEFINED(FPC) AND DEFINED(UNIX)}, dynlibs, sqlite3dyn{$IFEND};

var
  GChosen: string = '';

function SqliteLibraryCandidates: TSqliteLibNames;
var
  N: Integer;

  procedure Add(const S: string);
  var
    i: Integer;
  begin
    if S = '' then Exit;
    for i := 0 to N - 1 do
      if Result[i] = S then Exit;
    SetLength(Result, N + 1);
    Result[N] := S;
    Inc(N);
  end;

begin
  Result := nil;
  N := 0;
  Add(Trim(GetEnvironmentVariable('PASCLAW_SQLITE_LIB')));
  {$IF DEFINED(DARWIN)}
  Add('libsqlite3.dylib');
  Add('/usr/lib/libsqlite3.dylib');
  {$ELSEIF DEFINED(MSWINDOWS)}
  Add('sqlite3.dll');
  {$ELSE}
  { the development symlink first (what sqlite3dyn asks for, and what a
    -dev install points at the system's library), then the runtime
    package's own name }
  Add('libsqlite3.so');
  Add('libsqlite3.so.0');
  {$IFEND}
end;

function PickSqliteLibrary(const Names: array of string): string;
{$IF DEFINED(FPC) AND DEFINED(UNIX)}
var
  i: Integer;
  H: TLibHandle;
begin
  Result := '';
  for i := Low(Names) to High(Names) do
  begin
    if Names[i] = '' then Continue;
    H := LoadLibrary(Names[i]);
    if H <> NilHandle then
    begin
      UnloadLibrary(H);
      Exit(Names[i]);
    end;
  end;
end;
{$ELSE}
begin
  Result := '';
end;
{$IFEND}

function ChosenSqliteLibrary: string;
begin
  Result := GChosen;
end;

{$IF DEFINED(FPC) AND DEFINED(UNIX)}
procedure ChooseSqliteLibrary;
begin
  GChosen := PickSqliteLibrary(SqliteLibraryCandidates);
  if GChosen <> '' then
    sqlite3dyn.SQLiteDefaultLibrary := GChosen;
end;
{$IFEND}

initialization
  {$IF DEFINED(FPC) AND DEFINED(UNIX)}
  ChooseSqliteLibrary;
  {$IFEND}
end.
