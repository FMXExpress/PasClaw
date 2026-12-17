(*
  client_local_commands_tests -- what the desktop runs without a model
  (PasClaw.Client.LocalCommands).

  Two halves, and the second matters more than the first:

    - the sentences that ARE commands map to the action they name, with
      the politeness people type around them;
    - the sentences that are NOT -- a question, a request with more in it,
      a name that fits two things or none -- are left for the model. A
      matcher that runs "close notes" on the wrong window, or swallows
      "tile the windows and open the report", is worse than no matcher.
*)
program client_local_commands_tests;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes,
  PasClaw.Client.Api,
  PasClaw.Client.LocalCommands;

var
  Failures: Integer = 0;
  Ctx: TLocalContext;

procedure Fail(const Msg: string);
begin
  Inc(Failures);
  WriteLn('  FAIL: ', Msg);
end;

function Describe(const Acts: TDesktopActions): string;
begin
  if Length(Acts) = 0 then Exit('(none)');
  Result := Acts[0].Do_;
  if Acts[0].Key <> '' then Result := Result + ' key=' + Acts[0].Key;
  if Acts[0].Project <> '' then Result := Result + ' project=' + Acts[0].Project;
  if Acts[0].Id <> '' then Result := Result + ' id=' + Acts[0].Id;
  if Acts[0].At <> '' then Result := Result + ' at=' + Acts[0].At;
  if Acts[0].Size <> '' then Result := Result + ' size=' + Acts[0].Size;
end;

{ Text is a local command that means Want ("place key=files at=left size=half"). }
procedure Runs(const Text, Want: string);
var
  Acts: TDesktopActions;
  Got: string;
begin
  if MatchLocalCommand(Text, Ctx, Acts) <> lmActions then
  begin
    Fail('"' + Text + '" should run locally as ' + Want + ', but was left for the model');
    Exit;
  end;
  Got := Describe(Acts);
  if (Length(Acts) = 1) and (Got = Want) then
    WriteLn('  ok: "', Text, '" -> ', Got)
  else
    Fail('"' + Text + '" -> ' + Got + ', want ' + Want);
end;

{ Text goes to the model. }
procedure Leaves(const Text, Why: string);
var
  Acts: TDesktopActions;
begin
  if MatchLocalCommand(Text, Ctx, Acts) = lmNone then
    WriteLn('  ok: "', Text, '" is left for the model (', Why, ')')
  else
    Fail('"' + Text + '" ran locally as ' + Describe(Acts) + '; ' + Why);
end;

procedure Win(const Key, Caption: string);
begin
  SetLength(Ctx.Windows, Length(Ctx.Windows) + 1);
  Ctx.Windows[High(Ctx.Windows)].Key := Key;
  Ctx.Windows[High(Ctx.Windows)].Caption := Caption;
end;

procedure Proj(const Name, Title: string; HasApp: Boolean);
begin
  SetLength(Ctx.Projects, Length(Ctx.Projects) + 1);
  Ctx.Projects[High(Ctx.Projects)] := Default(TProjectRow);
  Ctx.Projects[High(Ctx.Projects)].Name := Name;
  Ctx.Projects[High(Ctx.Projects)].Title := Title;
  Ctx.Projects[High(Ctx.Projects)].HasApp := HasApp;
end;

var
  Acts: TDesktopActions;
begin
  Ctx := Default(TLocalContext);
  Win('files', 'Files');
  Win('browser', 'Browser');
  Win('app:notes', 'Notes');
  Win('chat:book-compare', 'Book Compare');
  Win('agentchat:head', 'Head of Marketing');
  Proj('notes', 'Notes', True);
  Proj('book-compare', 'Book Compare', True);
  Proj('tally-launch', 'Tally Launch', False);
  Proj('library', 'Library', True);          { the suite's app: same name as a built-in window }
  SetLength(Ctx.Styles, 3);
  Ctx.Styles[0] := 'Amiga1';
  Ctx.Styles[1] := 'BeOS Vintage';
  Ctx.Styles[2] := 'Windows 95';
  Ctx.DeskCur := 1;
  Ctx.DeskCount := 3;

  WriteLn('the sentence as the matcher reads it');
  if NormalizeCommand('Hey PasClaw, could you tile the windows, please?') = 'tile windows' then
    WriteLn('  ok: politeness and punctuation come off')
  else
    Fail('normalize: got "' + NormalizeCommand('Hey PasClaw, could you tile the windows, please?') + '"');

  WriteLn('the whole screen');
  Runs('tile', 'tile');
  Runs('Tile the windows', 'tile');
  Runs('please tile everything', 'tile');
  Runs('Hey PasClaw, could you tile the windows, please?', 'tile');
  Runs('cascade', 'cascade');
  Runs('minimize all', 'minimize_all');
  Runs('show the desktop', 'minimize_all');
  Runs('close all windows', 'close_all');
  Runs('refresh', 'refresh');

  WriteLn('built-in windows');
  Runs('open files', 'open_window key=files');
  Runs('open the file manager', 'open_window key=files');
  Runs('show me the log', 'open_window key=log');
  Runs('open projects', 'open_window key=tree');
  Runs('open needs you', 'open_window key=needs');

  WriteLn('projects');
  Runs('open notes', 'open_app project=notes');
  Runs('launch the Notes app', 'open_app project=notes');
  Runs('open Book Compare', 'open_app project=book-compare');
  Runs('open book-compare chat', 'open_chat project=book-compare');
  Runs('open chat for notes', 'open_chat project=notes');
  Runs('open tally launch', 'open_chat project=tally-launch');

  WriteLn('windows that are up');
  Runs('switch to head of marketing', 'focus key=agentchat:head');
  Runs('close files', 'close key=files');
  Runs('close the browser window', 'close key=browser');
  Runs('maximize browser', 'place key=browser at=center size=full');
  Runs('put files on the left', 'place key=files at=left size=half');
  Runs('move browser to the top right corner', 'place key=browser at=top-right size=quarter');
  Runs('put notes in the center', 'place key=app:notes at=center');
  Runs('snap files right', 'place key=files at=right size=half');

  WriteLn('styles and desktops');
  Runs('theme amiga1', 'theme id=Amiga1');
  Runs('use the BeOS Vintage style', 'theme id=BeOS Vintage');
  Runs('windows 95 theme', 'theme id=Windows 95');
  Runs('theme pasclaw', 'theme id=pasclaw');
  Runs('theme beos vintage vibes', 'theme id=BeOS Vintage');   { as the Display list names it }
  Runs('next desktop', 'desk id=next');
  Runs('go to desktop 2', 'desk id=2');
  Runs('desktop three', 'desk id=3');
  Runs('new desktop', 'desk id=new');

  WriteLn('help');
  if MatchLocalCommand('what can I type?', Ctx, Acts) = lmHelp then
    WriteLn('  ok: asking what can be typed is answered here')
  else
    Fail('"what can I type?" should be lmHelp');
  if Pos('tile', LocalCommandHelp) > 0 then WriteLn('  ok: and the answer lists the commands')
  else Fail('help does not list tile');

  WriteLn('what is NOT a local command');
  Leaves('tile the windows and open the report', 'there is more in the sentence');
  Leaves('why are the windows tiled?', 'a question');
  Leaves('open', 'nothing named');
  Leaves('open the quarterly report', 'nothing by that name');
  Leaves('open library', 'a built-in window and a project share the name');
  Leaves('close notes and files', 'two targets');
  Leaves('close everything except the browser', 'not the whole of a command');
  Leaves('close spreadsheet', 'no such window');
  Leaves('theme solarized', 'no such style here');
  Leaves('desktop 7', 'there are three desktops');
  Leaves('build me a stopwatch', 'that is the model''s');
  Leaves('files', 'a bare name is not a command');
  Leaves('tile'#10'and then tell me a joke', 'more than one line');
  Leaves('open notes ' + StringOfChar('x', 90), 'too long to be a command');
  Leaves('put files somewhere nice', 'not a place');

  { two windows by one name: the model's question }
  Win('chat:notes', 'Notes');
  Leaves('close notes', 'two windows are called Notes');
  Runs('open notes', 'open_app project=notes');       { opening still names one thing }

  { a desktop that does not know its desktops does not switch them }
  Ctx.DeskCount := 0;
  Leaves('next desktop', 'desktops unknown');

  WriteLn;
  if Failures = 0 then
    WriteLn('client_local_commands_tests: OK')
  else
  begin
    WriteLn('client_local_commands_tests: ', Failures, ' FAILED');
    Halt(1);
  end;
end.
