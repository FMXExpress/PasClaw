program doctor_tests;
(*
  Covers `pasclaw doctor`: both output modes and the exit-code contract.

  Runs the real binary against a synthetic PASCLAW_HOME so the checks see a
  known world -- a home with no config.json and no workspace exercises the
  WARN and FAIL paths, and a fully-populated one exercises PASS.

  The contract worth pinning is the exit code: 0 when nothing FAILs, 1
  otherwise. Anything reading `pasclaw doctor` in CI keys on that, and text
  wording is free to change.

  On Linux (FPC builds) there is a seventh check, tls: the TLS backend
  this process would use (PasClaw.Net.TLS), or a WARN naming what each
  one answered when none loads.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes, Process,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Doctor;

var
  BinPath, TmpRoot: string;

procedure Fail_(const Msg: string);
begin
  WriteLn('FAIL: ' + Msg);
  Halt(1);
end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin
  if not Cond then Fail_(Msg);
end;

{ Run `pasclaw doctor <Args>` under Home (plus the NAME=value in Env, if
  any); return the exit code, fill Output. }
function RunDoctor(const Home, Args: string; out Output: string;
                   const Env: string = ''): Integer;
var
  P: TProcess;
  M: TMemoryStream;
  Buf: array[0..4095] of Byte;
  N: Integer;
begin
  Result := -1;
  Output := '';
  P := TProcess.Create(nil);
  M := TMemoryStream.Create;
  try
    P.Executable := BinPath;
    P.Parameters.Add('--no-color');
    P.Parameters.Add('doctor');
    if Args <> '' then P.Parameters.Add(Args);
    P.Environment.Add('PASCLAW_HOME=' + Home);
    P.Environment.Add('PATH=' + GetEnvironmentVariable('PATH'));
    P.Environment.Add('HOME=' + GetEnvironmentVariable('HOME'));
    if Env <> '' then P.Environment.Add(Env);
    P.Options := [poUsePipes, poStderrToOutPut];
    P.Execute;
    while P.Running or (P.Output.NumBytesAvailable > 0) do
    begin
      while P.Output.NumBytesAvailable > 0 do
      begin
        N := P.Output.Read(Buf, SizeOf(Buf));
        if N > 0 then M.WriteBuffer(Buf, N);
      end;
      Sleep(20);
    end;
    Result := P.ExitCode;
    if M.Size > 0 then
    begin
      SetLength(Output, M.Size);
      M.Position := 0;
      M.ReadBuffer(Output[1], M.Size);
    end;
  finally
    M.Free;
    P.Free;
  end;
end;

procedure TestTextModeReportsEveryCheck;
var
  Home, Out_: string;
  Code: Integer;
begin
  Home := JoinPath(TmpRoot, 'home-text');
  ForceDirectories(JoinPath(Home, 'workspace'));
  Code := RunDoctor(Home, '', Out_);
  AssertTrue(Pos('config', Out_) > 0,    'text mode names the config check');
  AssertTrue(Pos('workspace', Out_) > 0, 'text mode names the workspace check');
  AssertTrue(Pos('memory', Out_) > 0,    'text mode names the memory check');
  AssertTrue(Pos('profile', Out_) > 0,   'text mode names the profile check');
  AssertTrue(Pos('toolchain', Out_) > 0, 'text mode names the toolchain check');
  AssertTrue(Pos('sessions', Out_) > 0,  'text mode names the sessions check');
  AssertTrue(Code = 0, 'a writable workspace with no config does not FAIL');
end;

procedure TestJsonModeParsesAndCarriesEveryCheck;
var
  Home, Out_: string;
  Code, i, Count_: Integer;
begin
  Home := JoinPath(TmpRoot, 'home-json');
  ForceDirectories(JoinPath(Home, 'workspace'));
  Code := RunDoctor(Home, '--json', Out_);
  AssertTrue(Pos('[', Out_) > 0, '--json emits an array');
  Count_ := 0;
  for i := 1 to Length(Out_) - 6 do
    if Copy(Out_, i, 7) = '"check"' then Inc(Count_);
  {$IFDEF LINUX}
  AssertTrue(Count_ = 7, 'seven checks in the JSON array, tls the seventh (got ' +
                         IntToStr(Count_) + ')');
  {$ELSE}
  AssertTrue(Count_ = 6, 'six checks in the JSON array (got ' +
                         IntToStr(Count_) + ')');
  {$ENDIF}
  AssertTrue(Pos('"level"', Out_) > 0,  '--json carries a level per check');
  AssertTrue(Pos('"reason"', Out_) > 0, '--json carries a reason per check');
  AssertTrue(Code = 0, '--json uses the same exit-code contract');
end;

{$IFDEF LINUX}
{ The tls check names the backend this process would use, with its
  library's version; when none loads it is a WARN (a local provider over
  http needs none) that says what each one answered. PASCLAW_TLS=bogus
  makes "none" happen on any machine. }
procedure TestTLSCheckNamesTheBackend;
var
  Home, Out_: string;
  Code: Integer;
begin
  Home := JoinPath(TmpRoot, 'home-tls');
  ForceDirectories(JoinPath(Home, 'workspace'));
  Code := RunDoctor(Home, '', Out_);
  AssertTrue((Pos('tls       openssl3 (OpenSSL ', Out_) > 0) or
             (Pos('tls       openssl10 (OpenSSL ', Out_) > 0) or
             (Pos('tls       curl (libcurl/', Out_) > 0) or
             (Pos('tls       no TLS backend loads', Out_) > 0),
             'the tls check names the backend and its version: ' + Out_);
  AssertTrue(Code = 0, 'the tls check does not FAIL the run');
  Code := RunDoctor(Home, '', Out_, 'PASCLAW_TLS=bogus');
  AssertTrue(Pos('WARN  tls       no TLS backend loads', Out_) > 0,
             'no backend loading is a WARN: ' + Out_);
  AssertTrue(Pos('bogus: not a TLS backend', Out_) > 0,
             'the WARN says what was tried: ' + Out_);
  AssertTrue(Code = 0, 'no TLS backend is a WARN, not a FAIL');
end;
{$ENDIF}

procedure TestMissingWorkspaceFails;
var
  Home, Out_: string;
  Code: Integer;
begin
  { A home with no workspace directory at all: the workspace check FAILs,
    so the command must exit 1. }
  Home := JoinPath(TmpRoot, 'home-broken');
  ForceDirectories(Home);
  Code := RunDoctor(Home, '', Out_);
  AssertTrue(Pos('FAIL', Out_) > 0, 'a missing workspace reports FAIL');
  AssertTrue(Code = 1, 'a FAILing check exits 1 (got ' + IntToStr(Code) + ')');
end;

(* The shape GET /v1/doctor answers with (PasClaw.Doctor.DoctorReportJSON),
   which the web UI and Studio read: {"ok", "checks":[{"name","level",
   "reason"}]}, levels lower-case, ok False as soon as one check FAILs and
   True with only WARNs. The CLI's --json keeps its own shape (above). *)
procedure TestReportJSON;
var
  C: TDoctorChecks;
  O, Item: TJsonObject;
  A: TJsonArray;
begin
  SetLength(C, 3);
  C[0].Name := 'config';    C[0].Level := dlPass; C[0].Reason := 'parsed "x"';
  C[1].Name := 'memory';    C[1].Level := dlWarn; C[1].Reason := 'no MEMORY.md';
  C[2].Name := 'workspace'; C[2].Level := dlFail; C[2].Reason := 'missing: /nope';
  O := TJsonObject.Parse(DoctorReportJSON(C));
  try
    AssertTrue(not O.GetBool('ok', True), 'a FAIL makes ok false');
    A := O.ChildArray('checks');
    AssertTrue((A <> nil) and (A.Count = 3), 'three checks in the report');
    Item := A.ItemObject(0);
    AssertTrue((Item.GetStr('name') = 'config') and (Item.GetStr('level') = 'pass') and
               (Item.GetStr('reason') = 'parsed "x"'), 'check 0 carries name / level / reason');
    AssertTrue(A.ItemObject(1).GetStr('level') = 'warn', 'warn is lower-case');
    AssertTrue(A.ItemObject(2).GetStr('level') = 'fail', 'fail is lower-case');
  finally
    O.Free;
  end;
  SetLength(C, 2);
  O := TJsonObject.Parse(DoctorReportJSON(C));
  try
    AssertTrue(O.GetBool('ok', False), 'WARNs alone leave ok true');
  finally
    O.Free;
  end;
  AssertTrue(DoctorChecksToCliJSON(C) <> '', 'the CLI form still renders');
  AssertTrue(Pos('"PASS"', DoctorChecksToCliJSON(C)) > 0, 'the CLI form keeps upper-case levels');
end;

begin
  TestReportJSON;
  BinPath := 'build/pasclaw';
  if not FileExists(BinPath) then
  begin
    WriteLn('FAIL: build/pasclaw missing -- run `make all` first');
    Halt(1);
  end;
  BinPath := ExpandFileName(BinPath);
  TmpRoot := JoinPath(GetTempDir, 'pasclaw-doctor-tests-' +
                       IntToStr(Random(MaxInt)));
  ForceDirectories(TmpRoot);
  try
    TestTextModeReportsEveryCheck;
    TestJsonModeParsesAndCarriesEveryCheck;
    {$IFDEF LINUX}
    TestTLSCheckNamesTheBackend;
    {$ENDIF}
    TestMissingWorkspaceFails;
    WriteLn('doctor_tests: OK');
  finally
    try RemoveDir(TmpRoot); except end;
  end;
end.
