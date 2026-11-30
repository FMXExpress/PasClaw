(*
  PasClaw.Projects.Links - which conversation is building which project.

  An app used to belong to a conversation only by name: the desktop files a
  project's chat as `desktop-<project>`, and the web UI showed the app beside
  a chat with that id and no other. A chat anywhere else -- the web UI's own,
  the CLI, a channel -- could build an app in projects/<p>/app/ and nothing
  connected the two.

  Now the agent's own work makes the connection. In a conversation S, when it

    - runs `project` action="create" or action="app", or
    - writes a file under projects/<p>/app/ with the file tools,

  S is linked to p (TSessionMeta.Project, the newest link wins), and the
  desktop event feed says so: `session-project` when the link is new, and
  `app-updated` whenever the app's files changed, so a pane showing the app
  reloads it while the turn is still running. `desktop-<project>` sessions
  stay linked to their project implicitly.

  The conversation of a tool call is the dispatching loop's SteeringKey
  (CurrentDispatchSessionKey), which every surface sets to its session id.
*)
unit PasClaw.Projects.Links;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

(* The turn dispatching on this thread worked on Project: link its
   conversation to it, and when AppChanged say the app's files changed. *)
procedure NoteProjectWork(const Project: string; AppChanged: Boolean);

{ The same for a named conversation. SessionId '' links nothing and only
  reports the change. }
procedure LinkConversation(const SessionId, Project: string; AppChanged: Boolean);

(* The project a conversation shows: its link (StoredProject is what its
   session file says, PendingSessionProject what this process linked
   since), else `desktop-<project>`'s own. '' when neither names a project
   that exists in the active workspace. *)
function ConversationProject(const SessionId, StoredProject: string): string;

(* The project whose app folder Path is in, resolved the way the file tools
   resolve it (relative = the sandbox workspace); '' when it is not under
   <workspace>/projects/<name>/app. *)
function AppProjectOfPath(const Path: string): string;

{ What the tool loop's OnToolDispatched hook does with one successful call:
  a file tool that wrote into a project's app folder notes the work.
  Exposed for tests. }
procedure NoteToolWrite(const ToolName, ArgsJSON: string);

implementation

uses
  SysUtils, Classes,
  PasClaw.JSON,
  PasClaw.Session.Store,
  PasClaw.Projects.Store,
  PasClaw.Desktop.Events,
  PasClaw.Tools.Sandbox,
  PasClaw.Tools.ToolLoop;

procedure LinkConversation(const SessionId, Project: string; AppChanged: Boolean);
var
  Prev: string;
begin
  if not IsSafeName(Project) then Exit;
  if (SessionId <> '') and IsSafeSessionId(SessionId) and
     not IsGatewayBucketSessionId(SessionId) then
  begin
    Prev := PendingSessionProject(SessionId);
    LinkSessionProject(SessionId, Project);
    if Prev <> Project then PublishSessionProject(Project, SessionId);
  end;
  if AppChanged then PublishAppUpdated(Project, SessionId);
end;

procedure NoteProjectWork(const Project: string; AppChanged: Boolean);
begin
  LinkConversation(CurrentDispatchSessionKey, Project, AppChanged);
end;

function ConversationProject(const SessionId, StoredProject: string): string;
const
  Prefix = 'desktop-';
begin
  Result := PendingSessionProject(SessionId);
  if Result = '' then Result := StoredProject;
  if (Result = '') and (Copy(SessionId, 1, Length(Prefix)) = Prefix) then
  begin
    Result := Copy(SessionId, Length(Prefix) + 1, MaxInt);
    { desktop-shell is the desktop's shell, not a project. }
    if Result = 'shell' then Result := '';
  end;
  if (Result <> '') and not (IsSafeName(Result) and ProjectExists(Result)) then
    Result := '';
end;

function AppProjectOfPath(const Path: string): string;
var
  Full, Root, Rest, P: string;
  I: Integer;
begin
  Result := '';
  if Trim(Path) = '' then Exit;
  Full := ExcludeTrailingPathDelimiter(ExpandFileName(ResolveWorkspacePath(Path)));
  Root := IncludeTrailingPathDelimiter(ExpandFileName(ProjectsRoot));
  if not PathInsideDirectory(Full, Root) then Exit;
  Rest := Copy(Full, Length(Root) + 1, MaxInt);       { <p>/app/... }
  I := Pos(PathDelim, Rest);
  if I = 0 then Exit;
  P := Copy(Rest, 1, I - 1);
  Rest := Copy(Rest, I + 1, MaxInt);
  if not IsSafeName(P) then Exit;
  if (Rest = 'app') or (Copy(Rest, 1, 4) = 'app' + PathDelim) then
    Result := P;
end;

{ The tools that write files, and where each names its targets. }
function IsFileWriter(const ToolName: string): Boolean;
begin
  Result := (ToolName = 'write_file') or (ToolName = 'append_file') or
            (ToolName = 'edit_file') or (ToolName = 'apply_patch') or
            (ToolName = 'fs_write') or (ToolName = 'fs_edit_hashline') or
            (ToolName = 'web_fetch');
end;

procedure NoteToolWrite(const ToolName, ArgsJSON: string);
var
  Obj: TJsonObject;
  Paths: TStringList;
  Patch: TEditedFilesArray;
  I: Integer;
  P: string;
begin
  if not IsFileWriter(ToolName) then Exit;
  Obj := nil;
  try
    Obj := TJsonObject.Parse(ArgsJSON);
  except
    Obj := nil;
  end;
  if Obj = nil then Exit;
  Paths := TStringList.Create;
  try
    Paths.Sorted := True;
    Paths.Duplicates := dupIgnore;
    if ToolName = 'web_fetch' then
      P := AppProjectOfPath(Obj.GetStr('save_to', ''))
    else
      P := AppProjectOfPath(Obj.GetStr('path', ''));
    if P <> '' then Paths.Add(P);
    CollectPatchPaths(Obj.GetStr('patch', ''), Patch, True);
    for I := 0 to High(Patch) do
    begin
      P := AppProjectOfPath(Patch[I]);
      if P <> '' then Paths.Add(P);
    end;
    for I := 0 to Paths.Count - 1 do
      NoteProjectWork(Paths[I], True);
  finally
    Paths.Free;
    Obj.Free;
  end;
end;

initialization
  OnToolDispatched := NoteToolWrite;

end.
