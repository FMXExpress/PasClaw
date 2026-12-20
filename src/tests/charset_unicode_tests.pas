program charset_unicode_tests;
(*
  ASCII-only character tests must not accept non-ASCII lookalikes.

  Delphi warns W1050 on `C in ['a'..'z']` for a WideChar, so these sites
  use CharInSet. Each check below uses a code point whose low byte is an
  ASCII character the set accepts, the case a byte-truncating test would
  get wrong: U+0161 ('a'), U+012C (',') and U+0131 ('1'). The input is the
  WideChar itself on Delphi and its UTF-8 bytes on FPC (see U).

    - BranchDirName replaces U+0161 (one dash per Char)
    - ParseDecisionReply does not take U+012C for an id separator
    - RenderSkillArguments does not take $U+0131 for $1

  Builds with FPC (make test-charset-unicode) and with Delphi as a console
  program.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}
{$IFDEF FPC}{$CODEPAGE UTF8}{$ENDIF}
{$APPTYPE CONSOLE}

uses
  SysUtils,
  PasClaw.Tools.Worktree,
  PasClaw.Decisions,
  PasClaw.Skills.Loader;

var
  Failures: Integer = 0;

procedure Check(Cond: Boolean; const Msg: string);
begin
  if Cond then WriteLn('  ok: ' + Msg)
  else begin WriteLn('FAIL: ' + Msg); Inc(Failures); end;
end;

{ One code point as the string the code reads: the WideChar itself on
  Delphi, its UTF-8 bytes on FPC. }
function U(CodePoint: Word): string;
begin
  {$IFDEF FPC}
  Result := string(UTF8Encode(WideString(WideChar(CodePoint))));
  {$ELSE}
  Result := string(WideChar(CodePoint));
  {$ENDIF}
end;

var
  R, Ans, Got, Want: string;
begin
  { U+0161 has low byte $61 'a'. }
  Got := BranchDirName('fix-' + U($0161) + 'x');
  Want := 'fix-' + StringOfChar('-', Length(U($0161))) + 'x';
  Check(Got = Want, 'BranchDirName replaces a non-ASCII letter (got "' + Got + '")');

  { U+012C has low byte $2C ','. }
  Check(not ParseDecisionReply('D2' + U($012C) + 'teal', R, Ans),
        'a non-ASCII char is not a decision id separator');
  Check(ParseDecisionReply('D2, teal', R, Ans) and (Ans = 'teal'),
        'an ASCII comma still is');

  { U+0131 has low byte $31 '1'. }
  Got := RenderSkillArguments('$' + U($0131) + ' $1', 'a b');
  Want := '$' + U($0131) + ' a b';
  Check(Got = Want, '$U+0131 is not $1, and $1 still absorbs the rest');

  if Failures > 0 then
  begin
    WriteLn(Failures, ' failure(s)');
    Halt(1);
  end;
  WriteLn('charset_unicode_tests: all passed');
end.
