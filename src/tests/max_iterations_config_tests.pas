program max_iterations_config_tests;
(*
  The max_iterations config key: the step limit of one turn.

  Until now the limit could only be set on a command line -- and the
  gateway's own notice told people to raise "max_iterations in config",
  a key that did not exist. It does now. Pinned here:

    - the key reads, writes and round-trips; 0 (each surface's default)
      is not written; a value outside 0..1000 loads as the nearest end;
    - what a save may store (ValidMaxIterations) and what counts as a
      whole number in the request (IsWholeNumberText);
    - precedence: a command-line flag, then the key, then the surface's
      built-in default (ResolveMaxIterations);
    - a saved change is listed as applied now, not after a restart;
    - the gateway's hint for raising the limit names things that exist;
    - its neighbour provider_timeout_seconds round-trips too: a value other
      than the default is written back (so `pasclaw model set` or any other
      save keeps it), the default is not.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  SysUtils, Classes,
  PasClaw.Config,
  PasClaw.Providers.Types,
  PasClaw.Gateway.ConfigApply,
  PasClaw.Gateway.Server,
  PasClaw.Tools.ToolLoop;

procedure Fail_(const Msg: string);
begin WriteLn('FAIL: ' + Msg); Halt(1); end;

procedure AssertTrue(Cond: Boolean; const Msg: string);
begin if not Cond then Fail_(Msg); end;

procedure AssertEqI(Got, Want: Integer; const Msg: string);
begin
  if Got <> Want then Fail_(Format('%s (got %d, want %d)', [Msg, Got, Want]));
end;

function Has(const Hay, Needle: string): Boolean;
begin Result := Pos(Needle, Hay) > 0; end;

function Loaded(const JSON: string): Integer;
var
  C: TConfig;
begin
  C := TConfig.Create;
  try
    C.FromJSON(JSON);
    Result := C.MaxIterations;
  finally
    C.Free;
  end;
end;

procedure TestRoundTrip;
var
  C: TConfig;
  J: string;
begin
  C := TConfig.Create;
  try
    AssertEqI(C.MaxIterations, 0, 'a fresh config leaves the limit to each surface');
    AssertTrue(not Has(C.ToJSON, '"max_iterations"'), '0 is not written out');
    C.FromJSON('{"max_iterations": 40}');
    AssertEqI(C.MaxIterations, 40, '40 is read');
    J := C.ToJSON;
    AssertTrue(Has(J, '"max_iterations"'), 'and written back');
  finally
    C.Free;
  end;
  AssertEqI(Loaded(J), 40, 'and survives the round trip');
  AssertEqI(Loaded('{"max_iterations": 0}'), 0, '0 stays 0');
  AssertEqI(Loaded('{"max_iterations": 1}'), 1, 'the low end');
  AssertEqI(Loaded('{"max_iterations": 1000}'), MaxIterationsCeiling, 'the high end');
  { A hand-edited file must still load. }
  AssertEqI(Loaded('{"max_iterations": -5}'), 0, 'a negative loads as 0');
  AssertEqI(Loaded('{"max_iterations": 5000}'), MaxIterationsCeiling, 'too many loads as the ceiling');
  { The wrap-up switch is a different key and is not caught up in this one. }
  C := TConfig.Create;
  try
    C.FromJSON('{"max_iterations": 12, "max_iterations_wrapup": false}');
    AssertEqI(C.MaxIterations, 12, 'both keys: the limit');
    AssertTrue(not C.MaxIterationsWrapUp, 'both keys: the wrap-up switch');
  finally
    C.Free;
  end;
  WriteLn('  ok: max_iterations reads, writes, round-trips and clamps on load');
end;

function LoadedTimeout(const JSON: string): Integer;
var
  C: TConfig;
begin
  C := TConfig.Create;
  try
    C.FromJSON(JSON);
    Result := C.ProviderTimeoutSec;
  finally
    C.Free;
  end;
end;

procedure TestProviderTimeoutRoundTrip;
var
  C: TConfig;
  J: string;
begin
  C := TConfig.Create;
  try
    AssertEqI(C.ProviderTimeoutSec, DefaultProviderTimeoutSeconds, 'a fresh config waits the default');
    AssertTrue(not Has(C.ToJSON, '"provider_timeout_seconds"'), 'the default is not written out');
    C.FromJSON('{"provider_timeout_seconds": 1800}');
    AssertEqI(C.ProviderTimeoutSec, 1800, '1800 is read');
    J := C.ToJSON;
    AssertTrue(Has(J, '"provider_timeout_seconds"'), 'and written back');
  finally
    C.Free;
  end;
  AssertEqI(LoadedTimeout(J), 1800, 'and survives load -> save -> load');
  C := TConfig.Create;
  try
    C.FromJSON('{"provider_timeout_seconds": 600}');
    AssertTrue(not Has(C.ToJSON, '"provider_timeout_seconds"'), 'the default read from a file is not written');
    C.FromJSON('{"provider_timeout_seconds": 0}');
    AssertTrue(not Has(C.ToJSON, '"provider_timeout_seconds"'), '0 (the default) is not written');
  finally
    C.Free;
  end;
  WriteLn('  ok: provider_timeout_seconds round-trips; the default is not written');
end;

procedure TestValidation;
begin
  AssertTrue(ValidMaxIterations(0), '0 is valid: use the defaults');
  AssertTrue(ValidMaxIterations(1), '1 is valid');
  AssertTrue(ValidMaxIterations(1000), '1000 is valid');
  AssertTrue(not ValidMaxIterations(-1), '-1 is refused');
  AssertTrue(not ValidMaxIterations(1001), '1001 is refused');
  AssertTrue(not ValidMaxIterations(High(Int64)), 'a huge number is refused');

  AssertTrue(IsWholeNumberText('40'), '40 is a whole number');
  AssertTrue(IsWholeNumberText(' 0 '), 'so is 0');
  AssertTrue(IsWholeNumberText('-3'), '-3 is one too (the range check refuses it)');
  AssertTrue(not IsWholeNumberText('"40"'), 'text is not');
  AssertTrue(not IsWholeNumberText('2.5'), 'a fraction is not');
  AssertTrue(not IsWholeNumberText('true'), 'a boolean is not');
  AssertTrue(not IsWholeNumberText('null'), 'null is not');
  AssertTrue(not IsWholeNumberText(''), 'nothing is not');
  AssertTrue(not IsWholeNumberText('-'), 'a bare minus is not');
  AssertTrue(not IsWholeNumberText('1e3'), 'an exponent is not');
  WriteLn('  ok: a save accepts whole numbers from 0 to 1000 and nothing else');
end;

procedure TestPrecedence;
begin
  { flag > key > built-in }
  AssertEqI(ResolveMaxIterations(True, 40, 12, 25), 40, 'the flag wins over the key');
  AssertEqI(ResolveMaxIterations(True, 40, 0, 25), 40, 'the flag wins over the default');
  AssertEqI(ResolveMaxIterations(True, 8, 12, 50), 8,
    'an explicit flag wins even when it equals another surface''s default');
  AssertEqI(ResolveMaxIterations(False, 40, 12, 25), 12,
    'no flag: the key, whatever the unset flag field holds');
  AssertEqI(ResolveMaxIterations(False, 0, 12, 25), 12, 'the key wins over the default');
  AssertEqI(ResolveMaxIterations(False, 0, 0, 25), 25, 'no flag, no key: the gateway''s 25');
  AssertEqI(ResolveMaxIterations(False, 0, 0, 8), 8, 'no flag, no key: the agent''s 8');
  AssertEqI(ResolveMaxIterations(False, 0, 0, 50), 50, 'no flag, no key: acp''s 50');
  AssertEqI(ResolveMaxIterations(True, 0, 12, 25), 1, 'never below one step');
  AssertEqI(ResolveMaxIterations(False, 0, 0, 0), 1, 'never below one step, from a default either');
  AssertEqI(GatewayDefaultMaxIter, 25, 'the gateway''s built-in default');
  WriteLn('  ok: precedence is flag, then max_iterations, then the surface''s default');
end;

procedure TestLiveApply;
var
  Live, Later: TStringList;
  Note: string;
begin
  AssertTrue(ConfigApplyKindOf('max_iterations') = cakLive, 'max_iterations applies now');
  AssertTrue(ConfigApplyKindOf('max_iterations_wrapup') = cakLive, 'so does the wrap-up switch');
  AssertTrue(ConfigApplyKindOf('max_iterations_other') = cakRestart,
    'a key that merely starts the same way does not');
  Live := TStringList.Create;
  Later := TStringList.Create;
  try
    ConfigChangeSplit('{"max_iterations":25,"log_level":"info"}',
                      '{"max_iterations":40,"log_level":"debug"}', True, Live, Later);
    AssertTrue(Live.IndexOf('max_iterations') >= 0, 'a changed limit is in the applied-now list');
    AssertTrue(Later.IndexOf('max_iterations') < 0, 'and not in the restart list');
    AssertTrue(Later.IndexOf('log_level') >= 0, 'while a restart key still waits');
    Note := ConfigApplyNote(Live, Later, True, False);
    AssertTrue(Has(Note, 'max_iterations'), 'the save note names it: ' + Note);
    { a key added where there was none, and one taken away }
    Live.Clear; Later.Clear;
    ConfigChangeSplit('{}', '{"max_iterations":40}', True, Live, Later);
    AssertTrue(Live.IndexOf('max_iterations') >= 0, 'set for the first time: applied now');
    Live.Clear; Later.Clear;
    ConfigChangeSplit('{"max_iterations":40}', '{}', True, Live, Later);
    AssertTrue(Live.IndexOf('max_iterations') >= 0, 'cleared: applied now');
  finally
    Live.Free;
    Later.Free;
  end;
  WriteLn('  ok: a saved max_iterations is listed as applied now');
end;

procedure TestHint;
var
  Loop: TToolLoopResult;
  S: string;
begin
  AssertTrue(Has(GatewayRaiseLimitHint, 'Steps per turn in Settings'), 'the hint names the Settings field');
  AssertTrue(Has(GatewayRaiseLimitHint, 'max_iterations'), 'and the key');
  AssertTrue(Has(GatewayRaiseLimitHint, '--max-iter'), 'and the flag');
  AssertTrue(not Has(GatewayRaiseLimitHint, 'pasclaw serve'),
    'without tying the flag to one command: gateway takes it too');
  Loop := Default(TToolLoopResult);
  Loop.HitMaxIterations := True;
  Loop.WrapUpDone := True;
  S := FormatMaxIterNotice(Loop, 25, GatewayRaiseLimitHint, True);
  AssertTrue(S = '[stopped at the 25-step limit -- reply "continue" to carry on, or raise ' +
                 'the limit (Steps per turn in Settings (`max_iterations` in config) or `--max-iter`)]',
    'the gateway''s one-line notice: ' + S);
  WriteLn('  ok: the gateway''s notice points at Settings, the key and the flag');
end;

begin
  TestRoundTrip;
  TestProviderTimeoutRoundTrip;
  TestValidation;
  TestPrecedence;
  TestLiveApply;
  TestHint;
  WriteLn('PASS');
end.
