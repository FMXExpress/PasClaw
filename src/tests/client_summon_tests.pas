(*
  client_summon_tests -- the Ask bar's hotkey chord, as the desktop and
  Studio read it from their settings (PasClaw.Client.Summon).

  The Win32 half (RegisterHotKey, the tray icon, the Run value) cannot run
  here; what can is the parser both apps put a typed chord through, and the
  not-supported answers the unit gives off Windows.
*)
program client_summon_tests;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes,
  PasClaw.Client.Summon;

var
  Failures: Integer = 0;

procedure Fail(const Msg: string);
begin
  Inc(Failures);
  WriteLn('  FAIL: ', Msg);
end;

procedure Good(const S, Want: string; Key: Cardinal);
var
  C: TSummonChord;
  Err: string;
begin
  if not ParseSummonChord(S, C, Err) then
    Fail('"' + S + '" refused: ' + Err)
  else if C.Text <> Want then
    Fail('"' + S + '" reads back as "' + C.Text + '", want "' + Want + '"')
  else if C.Key <> Key then
    Fail('"' + S + '" key ' + IntToStr(C.Key) + ', want ' + IntToStr(Key));
end;

procedure Bad(const S: string);
var
  C: TSummonChord;
  Err: string;
begin
  if ParseSummonChord(S, C, Err) then
    Fail('"' + S + '" accepted as ' + C.Text)
  else if Err = '' then
    Fail('"' + S + '" refused with no reason');
end;

var
  S: TSummon;
  Err: string;
begin
  WriteLn('client_summon_tests');

  Good('Ctrl+Alt+Space', 'Ctrl+Alt+Space', $20);
  Good(' ctrl + alt + space ', 'Ctrl+Alt+Space', $20);
  Good('Control+Option+k', 'Ctrl+Alt+K', Ord('K'));
  Good('alt+ctrl+SPACE', 'Ctrl+Alt+Space', $20);    { canonical order }
  Good('Win+Shift+F9', 'Win+Shift+F9', $70 + 8);
  Good('Cmd+Option+Space', 'Alt+Win+Space', $20);
  Good('ctrl+shift+7', 'Ctrl+Shift+7', Ord('7'));
  Good('Ctrl+F24', 'Ctrl+F24', $70 + 23);

  Bad('Space');                 { no modifier: every app would lose it }
  Bad('Shift+A');               { Shift alone, the same }
  Bad('Ctrl+Alt');              { no key }
  Bad('Ctrl+A+B');              { two keys }
  Bad('Ctrl++Space');           { an empty part }
  Bad('Ctrl+Enter');            { not a key the hotkey takes }
  Bad('Ctrl+F25');
  Bad('Ctrl+F0');

  if not SummonChordOff('') then Fail('"" should mean off');
  if not SummonChordOff(' Off ') then Fail('"Off" should mean off');
  if not SummonChordOff('none') then Fail('"none" should mean off');
  if SummonChordOff('Ctrl+Alt+Space') then Fail('a chord is not off');

  if DefaultSummonChord = '' then Fail('no default chord');

  { off Windows: the class answers, and says why it does nothing }
  if not SummonSupported then
  begin
    S := TSummon.Create('PasClaw Test');
    try
      if not S.SetHotkey('off', Err) then Fail('off refused: ' + Err);
      if S.SetHotkey('Ctrl+Alt+Space', Err) then
        Fail('a hotkey "registered" where there is none');
      if Err <> SummonNotSupported then
        Fail('unsupported hotkey said "' + Err + '"');
      if S.ShowTrayIcon(Err) or (Err <> SummonNotSupported) then
        Fail('tray icon: want not supported, got "' + Err + '"');
      if SetStartAtLogin('PasClaw Test', True, Err) then
        Fail('start at login "set" where there is none');
      if StartAtLoginOn('PasClaw Test') then Fail('start at login reads on');
      S.ShowAskBar;   { a no-op, and must not fail }
      if S.AskBarVisible then Fail('an Ask bar where there is none');
    finally
      S.Free;
    end;
  end;

  if Failures = 0 then
    WriteLn('client_summon_tests: all passed')
  else
  begin
    WriteLn('client_summon_tests: ', Failures, ' failure(s)');
    Halt(1);
  end;
end.
