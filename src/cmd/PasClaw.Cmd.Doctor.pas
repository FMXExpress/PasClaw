unit PasClaw.Cmd.Doctor;
(*
  PasClaw.Cmd.Doctor -- `pasclaw doctor`, an install diagnostic.

  Six checks (seven on Linux FPC builds), each reporting PASS / WARN /
  FAIL plus a one-line reason:

    config      config.json exists, parses, and names a resolvable
                default provider
    workspace   the active workspace directory exists and is writable
    memory      the memory directory, and whether MEMORY.md / SCARS.md
                are present
    profile     the profile this process resolved, and whether it applied
    toolchain   fpc on PATH -- skills may build code
    sessions    how many sessions are saved, and whether the newest parses
    tls         (Linux FPC builds only) the TLS backend https
                uses in this process -- openssl3, openssl10 or curl, with
                the library's version -- or WARN when none loads

  Exit code is 0 when nothing FAILs, 1 otherwise. A WARN never fails the
  run: it is the level for "works, but you are missing something optional"
  (no SCARS.md yet, no compiler when you may never build).

  --json emits the same results as a JSON array instead of text, so a
  CI step or the desktop UI can consume it without scraping.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

function Cmd_Doctor_Run(const Argv: array of string): Integer;

implementation

uses
  SysUtils, Classes,
  PasClaw.Config,
  PasClaw.CliUI,
  PasClaw.Doctor;       { the checks themselves, shared with the Doctor app }

function LevelColour(L: TCheckLevel): string;
begin
  case L of
    clPass: Result := Ansi.Green;
    clWarn: Result := Ansi.Yellow;
  else
    Result := Ansi.Red;
  end;
end;

function Cmd_Doctor_Run(const Argv: array of string): Integer;
var
  Cfg: TConfig;
  Results_: TCheckResultArray;
  AsJSON: Boolean;
  i: Integer;
  Failed: Boolean;
begin
  AsJSON := False;
  for i := 0 to High(Argv) do
    if (Argv[i] = '--json') or (Argv[i] = '-j') then AsJSON := True
    else if (Argv[i] = '-h') or (Argv[i] = '--help') then
    begin
      PrintLn('usage: pasclaw doctor [--json]');
      PrintLn;
      PrintLn('Diagnoses this install: config, workspace, memory, profile,');
      {$IF DEFINED(FPC) AND DEFINED(LINUX)}
      PrintLn('toolchain, sessions and the TLS backend. Exits 1 when any');
      PrintLn('check FAILs.');
      {$ELSE}
      PrintLn('toolchain and sessions. Exits 1 when any check FAILs.');
      {$IFEND}
      Exit(0);
    end;

  Cfg := LoadConfig('');
  try
    Results_ := RunDoctorChecks(Cfg);
  finally
    Cfg.Free;
  end;

  if AsJSON then
    PrintLn(DoctorChecksJSON(Results_))
  else
  begin
    PrintLn(Ansi.Bold + 'pasclaw doctor' + Ansi.Reset);
    PrintLn;
    for i := 0 to High(Results_) do
      PrintLn(LevelColour(Results_[i].Level) +
              Format('%-5s', [LevelName(Results_[i].Level)]) + Ansi.Reset +
              ' ' + Format('%-10s', [Results_[i].Name]) + Results_[i].Reason);
    PrintLn;
  end;

  Failed := False;
  for i := 0 to High(Results_) do
    if Results_[i].Level = clFail then Failed := True;
  if Failed then Result := 1 else Result := 0;
end;

end.
