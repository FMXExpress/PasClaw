program memory_auto_provision_tests;
(*
  The gateway fetches the local search models itself (memory_auto_provision,
  default on), since nobody runs `pasclaw memory provision`. What can be
  checked without downloading ~400 MB:

    - MissingSearchArtifacts on an empty home: the embedding side and the
      reranker are both missing when both are wanted, and neither is
      reported when it isn't wanted;
    - MaybeAutoProvision starts nothing when memory_auto_provision is off,
      or when PASCLAW_NO_AUTO_PROVISION is set -- which the Makefile sets
      for the whole suite, and this test refuses to run without, so it can
      never start a real download.

  The download itself was checked by hand against a fresh home (see the
  PR); it is the same MemProvStart the web UI's Memory dialog has used.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils,
  PasClaw.Config,
  PasClaw.Memory.Provision;

var
  Failures: Integer = 0;
  Home: string;
  NeedEmbed, NeedRerank: Boolean;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok   ', Msg)
  else begin WriteLn('  FAIL ', Msg); Inc(Failures); end;
end;

begin
  if (GetEnvironmentVariable('PASCLAW_HOME') = '') or
     (GetEnvironmentVariable('PASCLAW_NO_AUTO_PROVISION') <> '1') then
  begin
    WriteLn('  FAIL refusing to run without a scratch $PASCLAW_HOME and ' +
            'PASCLAW_NO_AUTO_PROVISION=1 (use: make test-memory-auto-provision)');
    Halt(1);
  end;
  Home := GetHome;

  WriteLn('what an empty home is missing');
  MissingSearchArtifacts(Home, True, True, '', NeedEmbed, NeedRerank);
  Check(NeedEmbed and NeedRerank, 'vector search and reranking wanted: both missing');
  MissingSearchArtifacts(Home, True, False, '', NeedEmbed, NeedRerank);
  Check(NeedEmbed and not NeedRerank, 'reranking off: the reranker is not asked for');
  MissingSearchArtifacts(Home, False, False, '', NeedEmbed, NeedRerank);
  Check(not NeedEmbed and not NeedRerank, 'neither wanted: nothing missing');

  WriteLn('when it may start a download');
  Check(not MaybeAutoProvision(Home, False, True, True, '', '2026-12-02'),
        'memory_auto_provision off: no download');
  ResetAutoProvisionDay;
  Check(not MaybeAutoProvision(Home, True, True, True, '', '2026-12-02'),
        'PASCLAW_NO_AUTO_PROVISION=1: no download');
  Check(not MemProvActive, 'and no job is running');
  Check(not DirectoryExists(Home + PathDelim + 'cache' + PathDelim + 'localvector'),
        'and nothing was fetched into the home');

  WriteLn;
  if Failures = 0 then WriteLn('memory_auto_provision_tests: OK')
  else begin WriteLn('memory_auto_provision_tests: ', Failures, ' failure(s)'); Halt(1); end;
end.
