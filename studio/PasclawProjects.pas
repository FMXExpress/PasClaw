unit PasclawProjects;
(*
  PasclawProjects - New app and Projects from Studio's chat, as the web
  chat's sheets do them (webui.html rcSheet / rcNewAppSubmit /
  rcProjectsLoad / rcOpenProject / rcProjectTurn), with no FMX in it so
  FPC builds and tests it (make test-studio-chat-files).

    - New app: what is missing before it can go (a name, and what it
      should do -- the agent's first message), the body of POST
      /v1/projects ({"title", "description"}), and what its answer says:
      the project's name (its slug), or the gateway's reason.
    - Projects: GET /v1/projects as rows -- the title, the line under it
      (its description, else its name) and what it has (its app's kind,
      "no app") -- and what the list says when it is loading, empty or
      could not be read.
    - A project's conversation is "desktop-<slug>", the one both desktops
      keep for it, and its turn goes the way the desktop sends one: only
      the new message (and the system prompt), the gateway holding the
      rest (session_context), filed as "Desktop: <slug>", with the project
      named in the top-level system field so the agent builds THAT app.
      A turn that replaces earlier ones (Retry, Edit) says how many of the
      gateway's last questions it replaces (session_rewind), worked out
      from the questions on screen against the stored ones
      (ProjectRewindFor, rcRewindFor's rule).

  What the app throws reaches the agent without Studio's help: Studio shows
  the page in a browser control of its own, not in a frame, so the app's
  SDK (pasclaw.js) is standalone there and reports to /v1/apps/<p>/errors
  itself, on the origin it was loaded from -- the FMX desktop's app
  windows' path -- and the gateway puts them in the project chat's prompt.
  The web forwards them only because its frame has no way to.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

const
  NewAppNameMax = 80;   { the web's <input maxlength> }
  ProjectsLoadingText = 'Loading' + '...';
  ProjectsFailedText = 'The projects could not be loaded.';
  ProjectsEmptyText = 'No projects yet. New app makes one.';
  NewAppSubText = 'A project of its own, with a conversation where the agent ' +
    'builds it. The app shows beside the chat as it is written.';

type
  TStudioProject = record
    Name: string;          { the slug }
    Title: string;
    Description: string;
    HasApp: Boolean;
    AppKind: string;
  end;
  TStudioProjects = array of TStudioProject;

{ What New app still needs ('' when it can go), and which field: 1 the
  name, 2 the idea. }
function NewAppCheck(const Name, Idea: string; out Field: Integer): string;
{ POST /v1/projects's body for New app. }
function NewAppBody(const Name, Idea: string): string;
(* POST /v1/projects's answer: True with the project's slug, or False and
   what to tell the person (the gateway's error, else the status). *)
function NewAppCreated(Status: Integer; const Body: string;
  out Slug, Err: string): Boolean;

{ GET /v1/projects's body as rows; False when it is not one. }
function ParseProjects(const Body: string; out Rows: TStudioProjects): Boolean;
function ProjectRowTitle(const P: TStudioProject): string;
function ProjectRowSub(const P: TStudioProject): string;
function ProjectRowKind(const P: TStudioProject): string;

{ A project's conversation, and the project a conversation is ('' when it
  is not "desktop-<slug>"). }
function ProjectSessionId(const Slug: string): string;
function ProjectOfSession(const SessionId: string): string;

{ The project turn's top-level system text and the title its session is
  filed under. }
function ProjectTurnSystem(const P: string): string;
function ProjectTurnTitle(const P: string): string;

{ The questions (user messages with text) of a stored session, GET
  /v1/sessions/<id>'s body, oldest first. False when it is not readable. }
function SessionUserTexts(const Body: string; out Users: TArray<string>): Boolean;

(* What a turn replaces of the gateway's copy: the fewest of its last
   questions to drop so the rest ends the way the questions on screen end
   (Kept: those still shown, without the one being sent). True with the
   first dropped question and how many; False when it replaces nothing,
   or when the two disagree (then nothing is cut). *)
function ProjectRewindFor(const Kept, Stored: array of string;
  out From: string; out Count: Integer): Boolean;

(* A chat request body as the project turn sends it: when SessionId is a
   project's conversation, its messages cut to the system ones and the
   last user one, session_context on, the title and system set, and
   session_rewind when HaveStored and the turn replaces some. Any other
   chat's body comes back as it was. *)
function ProjectTurnBody(const Body, SessionId: string;
  const Kept, Stored: array of string; HaveStored: Boolean): string;

implementation

uses
  PasClaw.JSON, PasclawText;

function NewAppCheck(const Name, Idea: string; out Field: Integer): string;
begin
  Field := 0;
  Result := '';
  if Trim(Name) = '' then
  begin
    Field := 1;
    Result := 'Give it a name.';
  end
  else if Trim(Idea) = '' then
  begin
    Field := 2;
    Result := 'Say what it should do -- that is the agent''s first message.';
  end;
end;

function NewAppBody(const Name, Idea: string): string;
var
  O: TJsonObject;
  N: string;
begin
  N := Trim(Name);
  if Length(N) > NewAppNameMax then
    N := Copy(N, 1, NewAppNameMax);
  O := TJsonObject.Create;
  try
    O.PutStr('title', N);
    O.PutStr('description', Trim(Idea));
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

function ParseObj(const Body: string): TJsonObject;
begin
  Result := nil;
  if Trim(Body) = '' then
    Exit;
  try
    Result := TJsonObject.Parse(Body);
  except
    Result := nil;
  end;
end;

function NewAppCreated(Status: Integer; const Body: string;
  out Slug, Err: string): Boolean;
var
  O, E: TJsonObject;
begin
  Slug := '';
  Err := '';
  O := ParseObj(Body);
  try
    if O <> nil then
    begin
      Slug := O.GetStr('name', '');
      Err := O.GetStr('error', '');
      if Err = '' then
      begin
        E := O.ChildObject('error');
        if E <> nil then
        try
          Err := E.GetStr('message', '');
        finally
          E.Free;
        end;
      end;
    end;
  finally
    O.Free;
  end;
  Result := (Status >= 200) and (Status < 300) and (Slug <> '');
  if Result then
    Err := ''
  else
  begin
    Slug := '';
    if Err = '' then
      Err := 'The project could not be made (http ' + IntToStr(Status) + ').';
  end;
end;

function ParseProjects(const Body: string; out Rows: TStudioProjects): Boolean;
var
  O, It: TJsonObject;
  A: TJsonArray;
  I, N: Integer;
begin
  SetLength(Rows, 0);
  Result := False;
  O := ParseObj(Body);
  if O = nil then
    Exit;
  try
    A := O.ChildArray('projects');
    if A = nil then
      Exit;
    try
      SetLength(Rows, A.Count);
      N := 0;
      for I := 0 to A.Count - 1 do
      begin
        It := A.ItemObject(I);
        if It = nil then
          Continue;
        try
          Rows[N].Name := It.GetStr('name', '');
          Rows[N].Title := It.GetStr('title', '');
          Rows[N].Description := It.GetStr('description', '');
          Rows[N].HasApp := It.GetBool('has_app', False);
          Rows[N].AppKind := It.GetStr('app_kind', '');
          if Rows[N].Name <> '' then
            Inc(N);
        finally
          It.Free;
        end;
      end;
      SetLength(Rows, N);
      Result := True;
    finally
      A.Free;
    end;
  finally
    O.Free;
  end;
end;

function ProjectRowTitle(const P: TStudioProject): string;
begin
  if P.Title <> '' then
    Result := P.Title
  else
    Result := P.Name;
end;

function ProjectRowSub(const P: TStudioProject): string;
begin
  if P.Description <> '' then
    Result := P.Description
  else
    Result := P.Name;
end;

function ProjectRowKind(const P: TStudioProject): string;
begin
  if not P.HasApp then
    Result := 'no app'
  else if P.AppKind <> '' then
    Result := P.AppKind
  else
    Result := 'app';
end;

function ProjectSessionId(const Slug: string): string;
begin
  Result := 'desktop-' + Slug;
end;

function ProjectOfSession(const SessionId: string): string;
begin
  { rcDesktopProject: only the name says so, not a linked project }
  Result := AppProjectOfSession(SessionId, '');
end;

function ProjectTurnSystem(const P: string): string;
begin
  Result := 'This conversation is the PasClaw project "' + P + '". Its app lives in projects/' +
    P + '/app/. When the user asks for something, build or change that app with the project ' +
    'tool (action="app", name="' + P + '") so it opens beside this chat, and keep the reply ' +
    'short -- the app is the answer.';
end;

function ProjectTurnTitle(const P: string): string;
begin
  Result := 'Desktop: ' + P;
end;

function SessionUserTexts(const Body: string; out Users: TArray<string>): Boolean;
var
  O, M: TJsonObject;
  A: TJsonArray;
  I, N: Integer;
  Role: string;
begin
  SetLength(Users, 0);
  Result := False;
  O := ParseObj(Body);
  if O = nil then
    Exit;
  try
    A := O.ChildArray('messages');
    Result := True;
    if A = nil then
      Exit;
    try
      SetLength(Users, A.Count);
      N := 0;
      for I := 0 to A.Count - 1 do
      begin
        M := A.ItemObject(I);
        if M = nil then
          Continue;
        try
          Role := M.GetStr('role', '');
          if Role = 'user' then
          begin
            Users[N] := M.GetStr('content', '');
            Inc(N);
          end;
        finally
          M.Free;
        end;
      end;
      SetLength(Users, N);
    finally
      A.Free;
    end;
  finally
    O.Free;
  end;
end;

function ProjectRewindFor(const Kept, Stored: array of string;
  out From: string; out Count: Integer): Boolean;
var
  D, HeadLen, I: Integer;
  Same: Boolean;
begin
  From := '';
  Count := 0;
  Result := False;
  for D := 0 to Length(Stored) do
  begin
    HeadLen := Length(Stored) - D;
    if HeadLen > Length(Kept) then
      Continue;
    { nothing of the stored copy left while questions remain on screen:
      the two disagree }
    if (HeadLen = 0) and (Length(Kept) > 0) and (Length(Stored) > 0) then
      Exit(False);
    Same := True;
    for I := 0 to HeadLen - 1 do
      if Stored[I] <> Kept[Length(Kept) - HeadLen + I] then
      begin
        Same := False;
        Break;
      end;
    if Same then
    begin
      if D = 0 then
        Exit(False);
      From := Stored[Length(Stored) - D];
      Count := D;
      Exit(True);
    end;
  end;
end;

function ProjectTurnBody(const Body, SessionId: string;
  const Kept, Stored: array of string; HaveStored: Boolean): string;
var
  P, From, Role: string;
  O, M, R: TJsonObject;
  A, Out_: TJsonArray;
  I, LastUser, Count: Integer;
begin
  Result := Body;
  P := ProjectOfSession(SessionId);
  if P = '' then
    Exit;
  O := ParseObj(Body);
  if O = nil then
    Exit;
  try
    Out_ := TJsonArray.Create;
    try
      A := O.ChildArray('messages');
      if A <> nil then
      try
        { the system messages, then the last message when it is the user's }
        for I := 0 to A.Count - 1 do
        begin
          M := A.ItemObject(I);
          if M = nil then
            Continue;
          try
            if M.GetStr('role', '') = 'system' then
              Out_.AddRaw(A.ItemRaw(I));
          finally
            M.Free;
          end;
        end;
        LastUser := A.Count - 1;
        if LastUser >= 0 then
        begin
          M := A.ItemObject(LastUser);
          if M <> nil then
          try
            Role := M.GetStr('role', '');
            if Role = 'user' then
              Out_.AddRaw(A.ItemRaw(LastUser));
          finally
            M.Free;
          end;
        end;
      finally
        A.Free;
      end;
      O.Remove('messages');
      O.PutArray('messages', Out_);
    finally
      Out_.Free;
    end;
    O.PutBool('session_context', True);
    O.PutStr('session_title', ProjectTurnTitle(P));
    O.PutStr('system', ProjectTurnSystem(P));
    if HaveStored and ProjectRewindFor(Kept, Stored, From, Count) then
    begin
      R := TJsonObject.Create;
      try
        R.PutStr('from', From);
        R.PutInt('count', Count);
        O.PutObject('session_rewind', R);
      finally
        R.Free;
      end;
    end;
    Result := O.ToJSON;
  finally
    O.Free;
  end;
end;

end.
