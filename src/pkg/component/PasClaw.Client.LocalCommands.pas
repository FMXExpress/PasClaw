(*
  PasClaw.Client.LocalCommands - what the desktop does without asking a
  model.

  "Ask PasClaw" sends every sentence to the model, which decides what it
  was. For "tile the windows" or "open files" that is a provider call, a
  second or more, and tokens, to learn what the sentence already said. This
  unit reads the sentence first: when the WHOLE of it is one of a small set
  of commands, with a target it can resolve to exactly one thing, the
  desktop runs it at once. Anything else -- a phrase it does not know, a
  name that fits two things or none -- is not a command, and goes to the
  model as before. It never guesses: a wrong instant action is worse than a
  right slow one.

  The idea is Opensky's (github.com/saadkamal/opensky, MIT), whose bar
  checks a typed or spoken phrase against built-in commands before it asks
  an AI. The phrases and the code here are PasClaw's own.

  No FireMonkey: the matcher takes what is on the desktop as plain data and
  answers with the actions the desktop already knows how to run
  (TDesktopAction), plus two it adds: open_window (a built-in window, by
  the Menu's name for it) and desk (another desktop).
*)
unit PasClaw.Client.LocalCommands;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Client.Api;

type
  { One open window: the key the desktop knows it by ('files',
    'app:notes', 'chat:notes') and what its title bar says. }
  TLocalWindow = record
    Key, Caption: string;
  end;
  TLocalWindows = array of TLocalWindow;

  TLocalContext = record
    Windows:   TLocalWindows;
    Projects:  TProjectRows;
    Styles:    TClientStrings;   { style names this desktop can switch to }
    DeskCur:   Integer;          { 1-based; 0 when desktops are unknown }
    DeskCount: Integer;
  end;

  TLocalMatch = (lmNone, lmActions, lmHelp);

const
  { The two actions this unit adds to the desktop's own. }
  LocalActOpenWindow = 'open_window';   { Key: files, browser, library, ... }
  LocalActDesk       = 'desk';          { Id: next, prev, new or a number }

{ lmActions with what to run; lmHelp when the sentence asks what can be
  typed; lmNone when it is not a local command (send it to the model). }
function MatchLocalCommand(const Text: string; const Ctx: TLocalContext;
  out Acts: TDesktopActions): TLocalMatch;

{ The sentence as the matcher reads it: lower case, punctuation and "the"
  gone, and the politeness around a request ("hey pasclaw, could you ...
  please") taken off. Public for tests. }
function NormalizeCommand(const Text: string): string;

{ What LocalCommandHelp prints: the commands, one per line. }
function LocalCommandHelp: string;

implementation

const
  { name the person types -> the Menu's key for the window }
  Builtins: array[0..31, 0..1] of string = (
    ('files', 'files'), ('file manager', 'files'), ('file browser', 'files'),
    ('browser', 'browser'), ('web browser', 'browser'),
    ('library', 'library'),
    ('log', 'log'), ('logs', 'log'),
    ('projects', 'tree'), ('project list', 'tree'), ('board', 'tree'),
    ('project board', 'tree'), ('task board', 'tree'),
    ('agents', 'agents'), ('agent list', 'agents'),
    ('needs you', 'needs'), ('needs', 'needs'), ('questions', 'needs'),
    ('display', 'display'), ('display properties', 'display'),
    ('styles', 'display'), ('themes', 'display'),
    ('console', 'console'), ('agent console', 'console'),
    ('setup', 'setup'), ('set up', 'setup'),
    ('connect', 'connect'), ('connection', 'connect'),
    ('chat', 'chat'), ('new chat', 'chat'),
    ('factory', 'factory'), ('teams', 'factory'));

{ ---------------------------------------------------------------- text -- }

{ Lower case; anything that is not a letter, a digit or a colon becomes a
  space; "the" dropped; spaces collapsed. Applied to the sentence and to
  every name it is compared with, so they meet in the same form. }
function KeyOf(const S: string): string;
var
  I: Integer;
  C: Char;
  Words: TStringList;
  Clean: string;
begin
  Clean := '';
  for I := 1 to Length(S) do
  begin
    C := S[I];
    if (C >= 'A') and (C <= 'Z') then C := Chr(Ord(C) + 32);
    if ((C >= 'a') and (C <= 'z')) or ((C >= '0') and (C <= '9')) or
       (C = ':') or (Ord(C) > 127) then
      Clean := Clean + C
    else if C = '''' then
      { an apostrophe joins: "i'd", "what's" }
    else
      Clean := Clean + ' ';
  end;
  Words := TStringList.Create;
  try
    Words.Delimiter := ' ';
    Words.StrictDelimiter := True;
    Words.DelimitedText := Clean;
    Result := '';
    for I := 0 to Words.Count - 1 do
      if (Words[I] <> '') and (Words[I] <> 'the') then
      begin
        if Result <> '' then Result := Result + ' ';
        Result := Result + Words[I];
      end;
  finally
    Words.Free;
  end;
end;

function StartsWith(const S, Prefix: string): Boolean;
begin
  Result := (Length(S) >= Length(Prefix)) and (Copy(S, 1, Length(Prefix)) = Prefix);
end;

function EndsWith(const S, Suffix: string): Boolean;
begin
  Result := (Length(S) >= Length(Suffix)) and
            (Copy(S, Length(S) - Length(Suffix) + 1, Length(Suffix)) = Suffix);
end;

{ S without Prefix and the space after it; False when S does not start
  with that whole word. }
function TakePrefix(var S: string; const Prefix: string): Boolean;
begin
  Result := StartsWith(S, Prefix + ' ');
  if Result then S := Copy(S, Length(Prefix) + 2, MaxInt);
end;

function TakeSuffix(var S: string; const Suffix: string): Boolean;
begin
  Result := EndsWith(S, ' ' + Suffix);
  if Result then SetLength(S, Length(S) - Length(Suffix) - 1);
end;

function NormalizeCommand(const Text: string): string;
const
  Lead: array[0..13] of string = (
    'hey pasclaw', 'hi pasclaw', 'ok pasclaw', 'okay pasclaw', 'pasclaw',
    'please', 'can you', 'could you', 'would you', 'will you',
    'i want to', 'id like to', 'i would like to', 'lets');
  Tail: array[0..3] of string = ('please', 'for me', 'now', 'thanks');
var
  I: Integer;
  Changed: Boolean;
begin
  Result := KeyOf(Text);
  repeat
    Changed := False;
    for I := 0 to High(Lead) do
      if TakePrefix(Result, Lead[I]) then Changed := True;
    for I := 0 to High(Tail) do
      if TakeSuffix(Result, Tail[I]) then Changed := True;
  until not Changed;
end;

function OneOf(const S: string; const Options: array of string): Boolean;
var
  I: Integer;
begin
  for I := 0 to High(Options) do
    if S = Options[I] then Exit(True);
  Result := False;
end;

function NumberOf(const S: string): Integer;
const
  Words: array[1..9] of string = ('one', 'two', 'three', 'four', 'five',
                                  'six', 'seven', 'eight', 'nine');
var
  I: Integer;
begin
  Result := StrToIntDef(S, 0);
  if (Result < 1) or (Result > 9) then Result := 0;
  for I := 1 to 9 do
    if S = Words[I] then Result := I;
end;

{ -------------------------------------------------------------- answers -- }

function Act(const Do_: string): TDesktopAction;
begin
  Result := Default(TDesktopAction);
  Result.Do_ := Do_;
end;

procedure One(out Acts: TDesktopActions; const A: TDesktopAction);
begin
  SetLength(Acts, 1);
  Acts[0] := A;
end;

{ Candidates, kept distinct: two ways of naming the same action are one. }
procedure AddCand(var Cands: TDesktopActions; const A: TDesktopAction);
var
  I: Integer;
begin
  for I := 0 to High(Cands) do
    if (Cands[I].Do_ = A.Do_) and (Cands[I].Key = A.Key) and
       (Cands[I].Project = A.Project) then Exit;
  SetLength(Cands, Length(Cands) + 1);
  Cands[High(Cands)] := A;
end;

{ ------------------------------------------------------------- targets -- }

{ Open windows the name fits: by key, by the part of the key after its
  colon ("notes" for app:notes), or by title bar. }
procedure WindowsNamed(const Name: string; const Ctx: TLocalContext;
  const Do_: string; var Cands: TDesktopActions);
var
  I, P: Integer;
  K, Bare: string;
  A: TDesktopAction;
  Stripped: string;
begin
  Stripped := Name;
  TakeSuffix(Stripped, 'window');
  for I := 0 to High(Ctx.Windows) do
  begin
    K := LowerCase(Ctx.Windows[I].Key);
    P := Pos(':', K);
    if P > 0 then Bare := KeyOf(Copy(K, P + 1, MaxInt)) else Bare := KeyOf(K);
    if (K = Stripped) or (Bare = Stripped) or
       (KeyOf(Ctx.Windows[I].Caption) = Stripped) then
    begin
      A := Act(Do_);
      A.Key := Ctx.Windows[I].Key;
      AddCand(Cands, A);
    end;
  end;
end;

{ Built-in windows and projects the name fits, as something to open. }
procedure OpenablesNamed(const Name: string; const Ctx: TLocalContext;
  var Cands: TDesktopActions);
var
  I: Integer;
  A: TDesktopAction;
  N, Proj: string;
  WantChat: Boolean;
begin
  N := Name;
  TakeSuffix(N, 'window');
  for I := 0 to High(Builtins) do
    if Builtins[I, 0] = N then
    begin
      A := Act(LocalActOpenWindow);
      A.Key := Builtins[I, 1];
      AddCand(Cands, A);
    end;

  { "notes", "notes app", "chat for notes", "notes chat" }
  Proj := N;
  WantChat := False;
  if TakePrefix(Proj, 'chat for') or TakePrefix(Proj, 'chat with') or
     TakeSuffix(Proj, 'chat') then
    WantChat := True
  else
    TakeSuffix(Proj, 'app');
  if Proj = '' then Exit;
  for I := 0 to High(Ctx.Projects) do
    if (KeyOf(Ctx.Projects[I].Name) = Proj) or
       ((Ctx.Projects[I].Title <> '') and (KeyOf(Ctx.Projects[I].Title) = Proj)) then
    begin
      if Ctx.Projects[I].HasApp and not WantChat then
        A := Act('open_app')
      else
        A := Act('open_chat');
      A.Project := Ctx.Projects[I].Name;
      AddCand(Cands, A);
    end;
end;

function StyleNorm(const S: string): string;
begin
  Result := StringReplace(KeyOf(S), ' ', '', [rfReplaceAll]);
end;

{ The style the name is, or '' when it is none of them or more than one. }
function StyleNamed(const Name: string; const Ctx: TLocalContext): string;
var
  I, Hits: Integer;
  Want: string;
begin
  Result := '';
  Want := StyleNorm(Name);
  { the desktop's list shows each style as "<name> Vibes"; either is it }
  if (Length(Want) > 5) and EndsWith(Want, 'vibes') then
    SetLength(Want, Length(Want) - 5);
  if Want = '' then Exit;
  if Want = 'pasclaw' then Exit('pasclaw');
  Hits := 0;
  for I := 0 to High(Ctx.Styles) do
    if StyleNorm(Ctx.Styles[I]) = Want then
    begin
      Result := Ctx.Styles[I];
      Inc(Hits);
    end;
  if Hits <> 1 then Result := '';
end;

{ "left", "top right", "center" -> the desktop's place words and the size
  that goes with them; False when it is not a place. }
function PlaceOf(const S: string; out At_, Size: string): Boolean;
var
  P: string;
begin
  P := S;
  if TakeSuffix(P, 'side') or TakeSuffix(P, 'half') or TakeSuffix(P, 'corner') or
     TakeSuffix(P, 'edge') then ;
  Result := True;
  Size := 'half';
  if OneOf(P, ['left', 'right', 'top', 'bottom']) then At_ := P
  else if OneOf(P, ['top left', 'top right', 'bottom left', 'bottom right']) then
  begin
    At_ := StringReplace(P, ' ', '-', []);
    Size := 'quarter';
  end
  else if OneOf(P, ['center', 'centre', 'middle']) then
  begin
    At_ := 'center';
    Size := '';
  end
  else
    Result := False;
end;

{ ---------------------------------------------------------------- match -- }

function MatchLocalCommand(const Text: string; const Ctx: TLocalContext;
  out Acts: TDesktopActions): TLocalMatch;
var
  S, Rest, Name, At_, Size, Style: string;
  Cands: TDesktopActions;
  A: TDesktopAction;
  N, P: Integer;
  Preps: array[0..4] of string;
  I: Integer;
begin
  Result := lmNone;
  SetLength(Acts, 0);
  SetLength(Cands, 0);
  { a sentence, not a paragraph or a pasted file }
  if (Length(Text) > 80) or (Pos(#10, Trim(Text)) > 0) then Exit;
  S := NormalizeCommand(Text);
  if S = '' then Exit;

  if OneOf(S, ['help', 'commands', 'local commands', 'what can i type',
               'what can i say', 'what commands are there']) then
    Exit(lmHelp);

  { ---- the whole screen }
  if OneOf(S, ['tile', 'tile windows', 'tile all', 'tile all windows',
               'tile everything', 'tile them', 'side by side',
               'windows side by side']) then
  begin
    One(Acts, Act('tile'));
    Exit(lmActions);
  end;
  if OneOf(S, ['cascade', 'cascade windows', 'cascade all',
               'cascade all windows', 'cascade everything', 'cascade them']) then
  begin
    One(Acts, Act('cascade'));
    Exit(lmActions);
  end;
  if OneOf(S, ['minimize all', 'minimize everything', 'minimize all windows',
               'minimize windows', 'minimise all', 'minimise everything',
               'minimise all windows', 'show desktop', 'hide all windows',
               'hide everything', 'clear screen']) then
  begin
    One(Acts, Act('minimize_all'));
    Exit(lmActions);
  end;
  if OneOf(S, ['close all', 'close everything', 'close all windows',
               'close windows']) then
  begin
    One(Acts, Act('close_all'));
    Exit(lmActions);
  end;
  if OneOf(S, ['refresh', 'reload', 'refresh projects', 'refresh board',
               'reload projects']) then
  begin
    One(Acts, Act('refresh'));
    Exit(lmActions);
  end;

  { ---- desktops }
  Rest := S;
  if TakePrefix(Rest, 'go to') or TakePrefix(Rest, 'switch to') or
     TakePrefix(Rest, 'show') then ;
  A := Act(LocalActDesk);
  if OneOf(Rest, ['next desktop', 'next desk']) then A.Id := 'next'
  else if OneOf(Rest, ['previous desktop', 'prev desktop',
                       'previous desk']) then A.Id := 'prev'
  else if OneOf(S, ['new desktop', 'add desktop', 'add a desktop',
                    'another desktop']) then A.Id := 'new'
  else if StartsWith(Rest, 'desktop ') then
  begin
    N := NumberOf(Copy(Rest, 9, MaxInt));
    if N > 0 then A.Id := IntToStr(N);
  end;
  if A.Id <> '' then
  begin
    { only on a desktop that knows its desktops, and only one that exists }
    if Ctx.DeskCount <= 0 then Exit;
    N := StrToIntDef(A.Id, 0);
    if (A.Id = 'new') and (Ctx.DeskCount >= 9) then Exit;
    if (N > 0) and (N > Ctx.DeskCount) then Exit;
    One(Acts, A);
    Exit(lmActions);
  end;

  { ---- a style: "theme amiga", "use amiga style", "amiga theme" }
  Name := '';
  Rest := S;
  if TakePrefix(Rest, 'theme') or TakePrefix(Rest, 'style') then
    Name := Rest
  else
  begin
    Rest := S;
    if TakePrefix(Rest, 'use') or TakePrefix(Rest, 'switch to') or
       TakePrefix(Rest, 'set') or TakePrefix(Rest, 'change to') then ;
    if TakeSuffix(Rest, 'theme') or TakeSuffix(Rest, 'style') then Name := Rest;
  end;
  if Name <> '' then
  begin
    Style := StyleNamed(Name, Ctx);
    if Style <> '' then
    begin
      A := Act('theme');
      A.Id := Style;
      One(Acts, A);
      Exit(lmActions);
    end;
  end;

  { ---- put a window somewhere: "put files on left", "move browser to
         top right", "maximize notes" }
  Rest := S;
  if TakePrefix(Rest, 'maximize') or TakePrefix(Rest, 'maximise') then
  begin
    WindowsNamed(Rest, Ctx, 'place', Cands);
    if Length(Cands) = 1 then
    begin
      Cands[0].At := 'center';
      Cands[0].Size := 'full';
      Acts := Cands;
      Exit(lmActions);
    end;
    Exit;
  end;
  if TakePrefix(Rest, 'put') or TakePrefix(Rest, 'move') or
     TakePrefix(Rest, 'place') or TakePrefix(Rest, 'snap') or
     TakePrefix(Rest, 'dock') then
  begin
    Preps[0] := ' on '; Preps[1] := ' to '; Preps[2] := ' at ';
    Preps[3] := ' in '; Preps[4] := ' ';
    for I := 0 to High(Preps) do
    begin
      { the last such word: a window can have "to" in its name }
      P := 0;
      N := 1;
      while N <= Length(Rest) - Length(Preps[I]) + 1 do
      begin
        if Copy(Rest, N, Length(Preps[I])) = Preps[I] then
        begin
          if PlaceOf(Copy(Rest, N + Length(Preps[I]), MaxInt), At_, Size) then
          begin
            P := N;
            Break;
          end;
        end;
        Inc(N);
      end;
      if P > 0 then
      begin
        WindowsNamed(Copy(Rest, 1, P - 1), Ctx, 'place', Cands);
        if Length(Cands) = 1 then
        begin
          Cands[0].At := At_;
          Cands[0].Size := Size;
          Acts := Cands;
          Exit(lmActions);
        end;
        Exit;
      end;
    end;
    Exit;
  end;

  { ---- close one window }
  Rest := S;
  if TakePrefix(Rest, 'close') or TakePrefix(Rest, 'dismiss') then
  begin
    WindowsNamed(Rest, Ctx, 'close', Cands);
    if Length(Cands) = 1 then
    begin
      Acts := Cands;
      Exit(lmActions);
    end;
    Exit;
  end;

  { ---- open or go to something: a window that is up, a built-in window,
         a project's app or chat }
  Rest := S;
  if TakePrefix(Rest, 'open up') or TakePrefix(Rest, 'open') or
     TakePrefix(Rest, 'show me') or TakePrefix(Rest, 'show') or
     TakePrefix(Rest, 'launch') or TakePrefix(Rest, 'start') or
     TakePrefix(Rest, 'go to') or TakePrefix(Rest, 'switch to') or
     TakePrefix(Rest, 'bring up') or TakePrefix(Rest, 'pull up') or
     TakePrefix(Rest, 'focus on') or TakePrefix(Rest, 'focus') then
  begin
    if TakePrefix(Rest, 'my') or TakePrefix(Rest, 'a') then ;
    { Something to open first -- opening what is already up raises it --
      and only when nothing by that name can be opened, a window that is
      up (an agent's chat, a running process). Two things by one name is
      the model's question, not ours. }
    OpenablesNamed(Rest, Ctx, Cands);
    if Length(Cands) = 0 then WindowsNamed(Rest, Ctx, 'focus', Cands);
    if Length(Cands) = 1 then
    begin
      Acts := Cands;
      Exit(lmActions);
    end;
  end;
end;

function LocalCommandHelp: string;
begin
  Result :=
    'These run on this desktop at once, with no model call. Anything else ' +
    'you type goes to PasClaw as before.' + sLineBreak +
    '  tile  /  cascade  /  minimize all  /  close all  /  refresh' + sLineBreak +
    '  open files | browser | library | log | projects | agents | needs you |' + sLineBreak +
    '       display | console | setup | connect | chat | factory' + sLineBreak +
    '  open <project>          its app, or its chat when it has no app' + sLineBreak +
    '  open <project> chat     its conversation' + sLineBreak +
    '  switch to <window>  /  close <window>  /  maximize <window>' + sLineBreak +
    '  put <window> on the left | right | top | bottom | top left | ... | center' + sLineBreak +
    '  theme <style name>' + sLineBreak +
    '  next desktop  /  previous desktop  /  desktop 2  /  new desktop' + sLineBreak +
    'A name has to fit exactly one thing; "please" and "could you" are fine.';
end;

end.
