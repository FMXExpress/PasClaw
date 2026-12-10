program sqlite_lib_tests;
(*
  sqlite_lib_tests - PasClaw.SqliteLib: the SQLite library the FPC build
  loads (issue #702).

  FPC's sqldb asks for libsqlite3.so, which on Linux only the SQLite
  development package installs; most machines have the runtime package
  alone (libsqlite3.so.0), and every SQLite feature failed there with
  "Can not load SQLite client library libsqlite3.so". PasClaw.SqliteLib
  picks a name that loads before the first open.

  Checked, in-process:
    - the names tried: PASCLAW_SQLITE_LIB first when set, then
      libsqlite3.so, then libsqlite3.so.0;
    - PickSqliteLibrary skips a name that does not load and takes the
      next; '' when none loads;
    - the chosen name is sqlite3dyn's default, and a TSQLite3Connection
      opened with nothing more than that creates, writes and reads a db;
    - a load failure's message says what to install (no quotes, no
      backslashes: it lands in hand-built JSON).

  usage: sqlite_lib_tests [runtime-only | env NAME]
    runtime-only   run where libsqlite3.so is absent (make test-sqlite-lib
                   hides it in a mount namespace): libsqlite3.so.0 must be
                   the one chosen, and the db must still open
    env NAME       run with PASCLAW_SQLITE_LIB=NAME: NAME must be chosen
                   (make passes the platform's runtime name:
                   libsqlite3.so.0, libsqlite3.dylib on macOS)
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, sqldb, sqlite3conn, sqlite3dyn, PasClaw.SqliteLib, PasClaw.Utils;

var
  Failures: Integer = 0;

procedure Check(const Name: string; Cond: Boolean);
begin
  if Cond then
    WriteLn('  ok   ', Name)
  else
  begin
    WriteLn('  FAIL ', Name);
    Inc(Failures);
  end;
end;

{ A db through sqldb exactly as the indexes open theirs: a table, a row,
  read back. }
function OpenAndUse(out Err: string): Boolean;
var
  Conn: TSQLite3Connection;
  Tx: TSQLTransaction;
  Q: TSQLQuery;
  Path: string;
begin
  Result := False;
  Err := '';
  Path := GetTempFileName('', 'sqlitelib');
  DeleteFile(Path);
  Conn := TSQLite3Connection.Create(nil);
  Tx := TSQLTransaction.Create(nil);
  Q := TSQLQuery.Create(nil);
  try
    try
      Conn.DatabaseName := Path;
      Conn.Transaction := Tx;
      Tx.DataBase := Conn;
      Q.DataBase := Conn;
      Q.Transaction := Tx;
      Conn.Open;
      Conn.ExecuteDirect('CREATE TABLE t (v TEXT)');
      Conn.ExecuteDirect('INSERT INTO t VALUES (''hello'')');
      Tx.Commit;
      Q.SQL.Text := 'SELECT v FROM t';
      Q.Open;
      Result := Q.Fields[0].AsString = 'hello';
      Q.Close;
      Conn.Close;
    except
      on E: Exception do
        Err := E.Message;
    end;
  finally
    Q.Free;
    Tx.Free;
    Conn.Free;
    DeleteFile(Path);
  end;
end;

procedure TestCandidates;
var
  C: TSqliteLibNames;
  i, IDev, IRun: Integer;
begin
  C := SqliteLibraryCandidates;
  IDev := -1;
  IRun := -1;
  for i := 0 to High(C) do
  begin
    if C[i] = 'libsqlite3.so' then IDev := i;
    if C[i] = 'libsqlite3.so.0' then IRun := i;
  end;
  {$IF DEFINED(LINUX)}
  Check('the runtime package''s libsqlite3.so.0 is tried', IRun >= 0);
  if GetEnvironmentVariable('PASCLAW_SQLITE_LIB') = '' then
    Check('after the development link libsqlite3.so', (IDev >= 0) and (IDev < IRun));
  {$ELSE}
  WriteLn('  skip candidate order: not Linux');
  {$IFEND}
  if GetEnvironmentVariable('PASCLAW_SQLITE_LIB') <> '' then
    Check('PASCLAW_SQLITE_LIB is tried first',
          (Length(C) > 0) and (C[0] = GetEnvironmentVariable('PASCLAW_SQLITE_LIB')));
end;

procedure TestPick;
var
  Good: string;
begin
  { the library this platform has -- libsqlite3.so.0 on Linux, the
    system's libsqlite3.dylib on macOS -- whatever the loader found }
  Good := ChosenSqliteLibrary;
  Check('a name that does not load is skipped for the next',
        (Good <> '') and (PickSqliteLibrary(['libsqlite3-not-installed.so', Good]) = Good));
  Check('none loads: empty',
        PickSqliteLibrary(['libsqlite3-not-installed.so', 'libnothing-here.so.9']) = '');
end;

procedure TestChosenOpens;
var
  Err: string;
begin
  WriteLn('  chosen = ', ChosenSqliteLibrary);
  Check('a library was chosen', ChosenSqliteLibrary <> '');
  Check('it is sqlite3dyn''s default', SQLiteDefaultLibrary = ChosenSqliteLibrary);
  Check('a db opens, takes a row and gives it back', OpenAndUse(Err));
  if Err <> '' then WriteLn('       ', Err);
end;

procedure TestHint;
var
  R: string;
begin
  R := SqliteOpenFailureReason(
    'Can not load SQLite client library "libsqlite3.so". Check your installation.');
  WriteLn('  reason = ', R);
  {$IF DEFINED(LINUX)}
  Check('a load failure says what to install', Pos('apt install libsqlite3-0', R) > 0);
  Check('and for the other distributions',
        (Pos('dnf install sqlite-libs', R) > 0) and (Pos('pacman -S sqlite', R) > 0));
  {$IFEND}
  Check('no quotes or backslashes', (Pos('"', R) = 0) and (Pos('\', R) = 0));
  Check('the driver''s own words kept', Pos('Can not load SQLite client library', R) > 0);
  Check('another failure gets no install hint',
        Pos('install', SqliteOpenFailureReason('unable to open database file')) = 0);
  Check('the fallback hint says it too',
        {$IF DEFINED(LINUX)}Pos('libsqlite3-0', SqliteBackendHint) > 0{$ELSE}True{$IFEND});
end;

var
  Mode: string;
begin
  Mode := LowerCase(ParamStr(1));
  if Mode = 'runtime-only' then
  begin
    WriteLn('sqlite lib, where only libsqlite3.so.0 is installed:');
    Check('libsqlite3.so does not load here (the -dev link is hidden)',
          PickSqliteLibrary(['libsqlite3.so']) = '');
    Check('libsqlite3.so.0 is the one chosen', ChosenSqliteLibrary = 'libsqlite3.so.0');
    TestChosenOpens;
  end
  else if Mode = 'env' then
  begin
    WriteLn('sqlite lib, PASCLAW_SQLITE_LIB=', GetEnvironmentVariable('PASCLAW_SQLITE_LIB'), ':');
    TestCandidates;
    Check('the named library is the one chosen',
          ChosenSqliteLibrary = GetEnvironmentVariable('PASCLAW_SQLITE_LIB'));
    TestChosenOpens;
  end
  else
  begin
    WriteLn('sqlite lib:');
    TestCandidates;
    TestPick;
    TestChosenOpens;
    TestHint;
  end;
  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('sqlite_lib_tests: OK');
end.
