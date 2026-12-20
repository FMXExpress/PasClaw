(*
  PasClaw.Apps - the app factory's runtime: manifests, serving, state, and
  blueprints.

  A project's app lives in projects/<name>/app/ and is described by app.json:

    {
      "name": "Spam Filter",
      "kind": "page | html | python | fpc | delphi",
      "entry": "index.html",
      "run":   "python3 main.py --port {port}",
      "build": "fpc src/spamfilter.pas",
      "window": { "width": 640, "height": 480, "icon": "Mail" },
      "permissions": { "network": ["imap.gmail.com:993"], "env": ["IMAP_PASSWORD"] }
    }

  Five kinds, cheapest first:

    page    a single static HTML document, no scripts. What an answer page is
            (see PasClaw.Pages). Nothing to run; the gateway serves it.
    html    a self-contained page WITH scripts, allowed to call this unit's
            state store so it can persist without a backend process.
    python  a script run through the shell backend.
    fpc     compiled with fpc, then launched as a native process.
    delphi  built via the delphi_build tool on a host with RAD Studio.

  Serving is deliberately narrow: ResolveAssetPath refuses anything that
  escapes the app directory, and only a known extension set is served. A
  generated app is untrusted code -- it is authored by a model, from text a
  web page may have influenced -- so the containment is here, in Pascal, not
  in the client.

  The state store is the reason `html` is worth having at all. Most useful
  small apps need a little persistence (filter rules, a todo list, a reading
  log) and spawning a Python process for that is absurd. Each app gets a
  key/value namespace at projects/<name>/app/state.json, reachable over HTTP
  at /v1/apps/<project>/state/<key>. Kept as JSON rather than SQLite so the
  user can read and edit their own data with a text editor -- these stores
  hold personal notes, not scale.
*)
unit PasClaw.Apps;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  TAppKind = (akNone, akPage, akHtml, akPython, akFpc, akDelphi);

  TAppInfo = record
    Project:     string;
    Name:        string;
    Kind:        TAppKind;
    Entry:       string;   { relative to app/ }
    Run:         string;   { shell template for python/native kinds }
    Build:       string;
    Width:       Integer;
    Height:      Integer;
    Icon:        string;
    Network:     string;   { comma-joined host:port list, for display/consent }
    EnvKeys:     string;   { comma-joined env var names the app expects }
    Exists:      Boolean;  { app.json present }
    EntryExists: Boolean;  { the entry file is actually there }
  end;

function AppKindToStr(K: TAppKind): string;
function StrToAppKind(const S: string): TAppKind;

{ Read projects/<project>/app/app.json. Exists=False when there is no app
  yet -- callers show "no app" rather than an error. }
function GetApp(const Project: string; out Info: TAppInfo): Boolean;

{ Write/merge an app manifest. Used by the blueprint importer and the suite
  seeder; the agent itself writes app.json with write_file like any other
  file, which is the point -- the manifest is editable source, not a private
  format. }
function WriteApp(const Project: string; const Info: TAppInfo;
  out Err: string): Boolean;

(* The workflow an app was made from: app.json's "workflow", which only
   `pasclaw workflow app` / POST /v1/workflows/<id>/app writes (the
   `project` tool merges the fields it knows and keeps this one as it is).
   '' when the manifest names none. The app action `workflow` runs this
   workflow and no other. *)
function AppWorkflowId(const Project: string): string;

{ True when the app can be opened in a desktop window without running
  anything (page/html). }
function AppIsServable(const Info: TAppInfo): Boolean;

(* True when the runner would actually start something.

   A client that offers Run for anything else gets "app.json has no run
   command" back, which is a 400 the user can do nothing with. Asking this
   first turns that into an app that simply opens instead. *)
function AppIsRunnable(const Info: TAppInfo): Boolean;

{ Map a request path under /apps/<project>/... to a real file inside the
  app directory. Returns '' when the project is unknown, the app has no
  files, the path escapes the app dir, or the extension isn't servable. }
function ResolveAssetPath(const Project, RelPath: string): string;

(* Is P a path that stays inside an app directory, judged on its text
   alone: relative, '/'-separated, no '.', '..' or empty segments, no
   backslash, drive letter or NUL. The rule the /apps/ route serves by,
   exposed for the `project` tool's writes. *)
function IsSafeAppRelPath(const P: string): Boolean;

(* Would writing RelPath in Project's app directory go through a link?
   True when the app directory itself, or any part of RelPath that already
   exists, is a symbolic link (a junction on Windows): text that passes
   IsSafeAppRelPath can still land outside the folder through one, and the
   text check cannot see it. *)
function AppPathCrossesLink(const Project, RelPath: string): Boolean;

(* What an app author has to know, in one place: where an app lives, the
   kinds, and what the gateway enforces on what it serves -- the CSP of
   AppContentSecurityPolicy, the sandboxed frame, and the pasclaw.js state
   store of AppSDK. The `project` tool's description carries it, so every
   chat knows it, and the desktop's task runs put it in their prompt. *)
function AppAuthoringRules: string;

{ MIME type for a served asset. }
function AssetContentType(const Path: string): string;

(* The app SDK, served virtually at /apps/<project>/pasclaw.js.

   An html app is sandboxed WITHOUT allow-same-origin, so it sits in an opaque
   origin and cannot fetch this gateway directly -- which is the point: if it
   could, it would also be same-origin with the desktop page and could read the
   operator's bearer token out of localStorage.

   So state goes through a broker. Inside the desktop the SDK posts a message
   to the parent, which performs the call scoped to THIS project and posts the
   answer back. Opened standalone (a plain tab, or the FMX client's browser
   window) the page is genuinely same-origin, and the SDK falls back to fetch.
   The app author writes the same two calls either way.

   Injected with the project name so an app cannot address another app's
   store even by editing its own copy of the SDK -- the broker re-checks. *)
function AppSDK(const Project: string): string;

(* The frame key: a per-project capability in the URL the operator's UI
   frames an app from, /apps/<project>/~<key>/.

   An app frame is sandboxed without allow-same-origin, so its origin is
   opaque, and everything it loads as a CORS request -- an ES module, an
   import, a <script crossorigin>, a fetch() of its own files -- goes out
   with `Origin: null`. A gateway with no token refuses that origin (any
   other site's sandboxed frame sends it too), and the browser takes no
   answer without Access-Control-Allow-Origin anyway. The key is what tells
   the app's own frame apart: the hex of the first 16 bytes of
   HMAC-SHA256(secret, project), the secret 32 random bytes made once per
   process. Only the operator's UI is handed it (GET /v1/apps/<p>'s url), so
   another site cannot build the URL, and a restart retires every key handed
   out. '' when the system has no random source -- then there are no keyed
   URLs, and apps are framed from /apps/<p>/ as before. *)
function AppFrameKey(const Project: string): string;

(* Where the operator's UI frames Project's app from: /apps/<p>/~<key>/,
   or /apps/<p>/ when there is no key. *)
function AppFrameURL(const Project: string): string;

(* Is Seg a key segment by its shape: '~' and 32 hex digits? An /apps/ path
   whose third segment has this shape is a keyed path, served only with
   the right key; any other segment is an ordinary path inside the app. *)
function IsAppFrameKeySegment(const Seg: string): Boolean;

(* Is Seg ('~' + key) Project's frame key? Compared in constant time. *)
function AppFrameKeyMatches(const Project, Seg: string): Boolean;

{ Content-Security-Policy for served app content. `page` kind gets a
  script-free policy; `html` may run its own inline scripts but may not
  reach any other origin. Neither may be framed by a foreign site.
  RequestHost is the Host header the content was asked for under, which
  names the desktop allowed to frame it (SetFrameParentPort). }
(* An html app's page with the SDK in it: a <script src="pasclaw.js">
   just inside <head> (else <html>, else at the top) when the page does not
   name pasclaw.js already. The SDK is what reports the app's runtime
   errors to the agent building it (PasClaw.Apps.Errors), and an app that
   keeps no data had no reason to include it. *)
function WithAppSDK(const Html: string): string;

function AppContentSecurityPolicy(Kind: TAppKind;
                                  const RequestHost: string = ''): string;

(* The origin allowed to FRAME app content, besides the app's own.

   When apps are served from their own port (the isolated arrangement), the
   desktop is a different origin -- so a bare `frame-ancestors 'self'` would
   stop the desktop displaying its own apps. SetFrameParentPort names the
   desktop's port: the parent is that port under the same name the app was
   asked for, so a desktop opened as localhost, 127.0.0.1, 0.0.0.0 or a LAN
   address frames apps from the same name on the apps port. A fixed origin
   (SetFrameParentOrigin) is the fallback for a request with no usable Host.
   Neither set (the default) keeps the strict same-origin rule. *)
procedure SetFrameParentOrigin(const Origin: string);
procedure SetFrameParentPort(Port: Integer);

(* http://<the host of HostHeader>:<Port> -- the origin on another port of
   the machine a request addressed. '' when HostHeader is empty or is not a
   plain host[:port] (a v6 host keeps its brackets). *)
function SiblingOrigin(const HostHeader: string; Port: Integer): string;

{ ---- per-app state store ---- }

function StateGet(const Project, Key: string; out Value: string): Boolean;
function StateSet(const Project, Key, Value: string; out Err: string): Boolean;
function StateDelete(const Project, Key: string; out Err: string): Boolean;
function StateKeys(const Project: string): TStringList;   { caller frees }

{ ---- blueprints ---- }

{ Serialise a project's app + manifests as a single JSON document: the app's
  files (text only) plus project.json and the task titles. Deliberately does
  NOT include state.json, job history, or anything from the environment --
  a blueprint is the software, not the data or the secrets. }
function ExportBlueprint(const Project: string; out Err: string): string;

{ Instantiate a blueprint as a new project. Returns the new project slug. }
function ImportBlueprint(const BlueprintJSON, PreferredName: string;
  out Err: string): string;

implementation

uses
  SyncObjs,
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Crypto.HMAC,      { HMAC-SHA256 + ConstantTimeEqual -- the frame key }
  PasClaw.Crypto.Random,    { GetRandomBytes -- the frame key's secret }
  PasClaw.Projects.Store;

const
  { Extensions the gateway will serve out of an app directory. An allowlist,
    not a denylist: a generated app has no business shipping a .so, and a
    typo in a denylist is a hole. }
  ServableExts: array[0..16] of string =
    ('.html', '.htm', '.css', '.js', '.json', '.svg', '.png', '.jpg',
     '.jpeg', '.gif', '.webp', '.ico', '.txt', '.md', '.woff', '.woff2', '.map');

  MaxStateValue = 1024 * 1024;      { 1 MiB per key }
  MaxBlueprintFile = 512 * 1024;    { skip anything bigger when exporting }

var
  { The desktop's origin, when apps are served from a separate one. }
  GFrameParent: string = '';
  GFrameParentPort: Integer = 0;

function AppKindToStr(K: TAppKind): string;
begin
  case K of
    akPage:   Result := 'page';
    akHtml:   Result := 'html';
    akPython: Result := 'python';
    akFpc:    Result := 'fpc';
    akDelphi: Result := 'delphi';
    else      Result := '';
  end;
end;

function StrToAppKind(const S: string): TAppKind;
var
  L: string;
begin
  L := LowerCase(Trim(S));
  if      L = 'page'   then Result := akPage
  else if L = 'html'   then Result := akHtml
  else if L = 'python' then Result := akPython
  else if L = 'fpc'    then Result := akFpc
  else if L = 'delphi' then Result := akDelphi
  else Result := akNone;
end;

function AppIsServable(const Info: TAppInfo): Boolean;
begin
  Result := Info.Exists and (Info.Kind in [akPage, akHtml]);
end;

function AppIsRunnable(const Info: TAppInfo): Boolean;
begin
  { Not "is it a process kind" but "would the runner start something": an app
    the runner would refuse must never be offered a Run button. That refusal
    -- "app.json has no run command" -- is the whole of this.

    So this has to mirror PlannedCommand exactly, including the part where a
    python app with no run line gets `python3 <entry>` synthesised for it.
    Demanding an explicit command here would have taken the Run button away
    from every python app that has always worked without one. }
  Result := Info.Exists and (Info.Kind in [akPython, akFpc, akDelphi]) and
            ((Trim(Info.Run) <> '') or (Info.Kind = akPython));
end;

{ Reject any path that could leave the app directory. Checked on the raw
  request text BEFORE it is joined to anything: '..' segments, absolute
  paths, drive letters, backslashes and NULs all disqualify it outright.
  Belt and braces -- the resolved path is re-checked against the app dir
  prefix afterwards too. }
function IsSafeRelPath(const P: string): Boolean;
var
  I: Integer;
  Parts: TStringList;
begin
  Result := False;
  if P = '' then Exit;
  if Pos(#0, P) > 0 then Exit;
  if Pos('\', P) > 0 then Exit;
  if P[1] = '/' then Exit;
  if (Length(P) > 1) and (P[2] = ':') then Exit;
  Parts := SplitToList(P, '/');
  try
    for I := 0 to Parts.Count - 1 do
    begin
      if Parts[I] = '' then Exit;      { '//' or a trailing slash }
      if Parts[I] = '.' then Exit;
      if Parts[I] = '..' then Exit;
    end;
  finally
    Parts.Free;
  end;
  Result := True;
end;

(* Does this document run script of its own?

   `<script` is the obvious form and not the only one. A generated page that
   wires its buttons up with onclick="" and does the rest in an onload=""
   handler contains no script tag at all, and under `page`'s script-free CSP
   every one of those handlers is dead -- an app that opens and does nothing.

   So look for an inline event attribute too: whitespace, `on`, letters, `=`.
   That is deliberately generic (onclick, onload, onsubmit, oninput, and the
   next one someone invents) and deliberately anchored on the preceding space
   so ordinary prose like "reason=" cannot trip it.

   Guessing wrong in this direction costs a looser policy on a document that
   did not need one. Guessing wrong the other way ships a broken app. *)
function BodyRunsScript(const Body: string): Boolean;
var
  I, J, N: Integer;
begin
  Result := True;
  if Pos('<script', Body) > 0 then Exit;
  if Pos('javascript:', Body) > 0 then Exit;

  N := Length(Body);
  I := 1;
  while I < N - 2 do
  begin
    if ((Body[I] = ' ') or (Body[I] = #9) or (Body[I] = #10) or
        (Body[I] = #13)) and (Body[I + 1] = 'o') and (Body[I + 2] = 'n') then
    begin
      J := I + 3;
      while (J <= N) and (Body[J] >= 'a') and (Body[J] <= 'z') do
        Inc(J);
      if J > I + 3 then                { at least one letter after "on" }
      begin
        while (J <= N) and ((Body[J] = ' ') or (Body[J] = #9)) do
          Inc(J);
        if (J <= N) and (Body[J] = '=') then Exit;
      end;
      I := J;
      Continue;
    end;
    Inc(I);
  end;

  Result := False;
end;

(* Work out what an app IS when its manifest does not say usably.

   `kind` is written by the model, and a model that writes "web", "static",
   "webapp" or nothing at all produced a manifest that mapped to akNone --
   which is neither servable nor runnable. The desktop then offered the only
   thing left, a Run button, and the runner answered "app.json has no run
   command". An HTML app you cannot open because of one word.

   The evidence is already on disk, so use it rather than failing:

     a run command            -> a process app, typed by its entry
     an .html/.htm entry      -> a document; html when the file actually
                                 runs script of its own, else page
     a .py entry              -> python

   The script sniff decides page vs html rather than defaulting, because
   the two differ only in their Content-Security-Policy: `page` is
   script-free. Granting scripts to a file that has none would loosen the
   policy for nothing; refusing them to a file that has them would ship a
   broken app. Reading the entry answers it exactly.

   Nothing here overrides a manifest that DOES name a kind -- an explicit
   `page` stays script-free even if the file has a script tag, which is the
   author's call to make and ours to honour. *)
function InferAppKind(const Dir: string; const Info: TAppInfo): TAppKind;
var
  Ext, Body, EntryPath, DirNorm: string;
begin
  Result := Info.Kind;
  if Result <> akNone then Exit;          { the manifest said; respect it }

  Ext := LowerCase(ExtractFileExt(Info.Entry));

  { A run command means a program, whatever else is true. }
  if Trim(Info.Run) <> '' then
  begin
    if Ext = '.py' then Exit(akPython);
    if (Ext = '.pas') or (Ext = '.lpr') or (Ext = '.dpr') then Exit(akFpc);
    Exit(akPython);   { the overwhelmingly common generated case }
  end;

  if Ext = '.py' then Exit(akPython);

  if (Ext = '.html') or (Ext = '.htm') then
  begin
    { The entry name comes out of a model-written manifest, so it is treated
      like any other untrusted path: the same two barriers ResolveAssetPath
      uses, applied before the file is opened rather than after. An entry that
      escapes the app directory is never read -- and since nothing outside the
      directory can be served either, the tighter script-free policy is the
      honest answer for it. }
    if not IsSafeRelPath(Info.Entry) then Exit(akPage);
    EntryPath := JoinPath(Dir, Info.Entry);
    DirNorm := IncludeTrailingPathDelimiter(NormalizePathSep(Dir));
    if not HasPrefix(NormalizePathSep(EntryPath), DirNorm) then Exit(akPage);

    Body := '';
    if FileExists(EntryPath) then Body := LowerCase(ReadFileText(EntryPath));
    if BodyRunsScript(Body) then Exit(akHtml);
    Exit(akPage);
  end;

  Result := akNone;
end;

function GetApp(const Project: string; out Info: TAppInfo): Boolean;
var
  Dir, Path: string;
  Obj, Win, Perm: TJsonObject;
  Arr: TJsonArray;
  I: Integer;
  S: string;
begin
  Result := False;
  FillChar(Info, SizeOf(Info), 0);
  Info.Project := ''; Info.Name := ''; Info.Entry := ''; Info.Run := '';
  Info.Build := ''; Info.Icon := ''; Info.Network := ''; Info.EnvKeys := '';
  Info.Kind := akNone;
  Info.Width := 640;
  Info.Height := 480;

  Dir := ProjectAppDir(Project);
  if Dir = '' then Exit;
  Info.Project := Project;
  Path := JoinPath(Dir, 'app.json');
  if not FileExists(Path) then
    Exit(True);   { valid answer: this project has no app yet }

  try
    Obj := TJsonObject.Parse(ReadFileText(Path));
  except
    Exit(True);   { a broken manifest reads as "no app", never as a crash }
  end;
  try
    Info.Exists := True;
    Info.Name   := Obj.GetStr('name', Project);
    Info.Kind   := StrToAppKind(Obj.GetStr('kind', ''));
    Info.Entry  := Obj.GetStr('entry', '');
    Info.Run    := Obj.GetStr('run', '');
    Info.Build  := Obj.GetStr('build', '');
    { "type" is what a model reaches for about as often as "kind"; reading
      it as a synonym costs nothing and saves a manifest from being
      unopenable over a word. }
    if Info.Kind = akNone then
      Info.Kind := StrToAppKind(Obj.GetStr('type', ''));

    Win := Obj.ChildObject('window');
    if Win <> nil then
    begin
      Info.Width  := Integer(Win.GetInt('width', 640));
      Info.Height := Integer(Win.GetInt('height', 480));
      Info.Icon   := Win.GetStr('icon', '');
    end;

    Perm := Obj.ChildObject('permissions');
    if Perm <> nil then
    begin
      Arr := Perm.ChildArray('network');
      if Arr <> nil then
        for I := 0 to Arr.Count - 1 do
        begin
          S := Arr.ItemStr(I, '');
          if S = '' then Continue;
          if Info.Network <> '' then Info.Network := Info.Network + ', ';
          Info.Network := Info.Network + S;
        end;
      Arr := Perm.ChildArray('env');
      if Arr <> nil then
        for I := 0 to Arr.Count - 1 do
        begin
          S := Arr.ItemStr(I, '');
          if S = '' then Continue;
          if Info.EnvKeys <> '' then Info.EnvKeys := Info.EnvKeys + ', ';
          Info.EnvKeys := Info.EnvKeys + S;
        end;
    end;
  finally
    Obj.Free;
  end;

  { Default entry by kind, so a manifest that omits it still opens. }
  if Info.Entry = '' then
    case Info.Kind of
      akPage, akHtml: Info.Entry := 'index.html';
      akPython:       Info.Entry := 'main.py';
    end;
  if Info.Entry <> '' then
    Info.EntryExists := FileExists(JoinPath(Dir, Info.Entry));

  { Last, because it reads the entry file: a manifest that did not name a
    usable kind gets one worked out from what is actually there. }
  Info.Kind := InferAppKind(Dir, Info);
  Result := True;
end;

function AppWorkflowId(const Project: string): string;
var
  Dir, Path: string;
  Obj: TJsonObject;
begin
  Result := '';
  Dir := ProjectAppDir(Project);
  if Dir = '' then Exit;
  Path := JoinPath(Dir, 'app.json');
  if not FileExists(Path) then Exit;
  Obj := JsonTryParse(ReadFileText(Path));
  if Obj = nil then Exit;
  try
    Result := Trim(Obj.GetStr('workflow', ''));
  finally
    Obj.Free;
  end;
end;

function WriteApp(const Project: string; const Info: TAppInfo;
  out Err: string): Boolean;
var
  Dir: string;
  Obj, Win: TJsonObject;
begin
  Err := '';
  Result := False;
  Dir := ProjectAppDir(Project);
  if Dir = '' then
  begin
    Err := 'not a project name: ' + Project;
    Exit;
  end;
  if not ProjectExists(Project) then
  begin
    Err := 'no such project: ' + Project;
    Exit;
  end;
  EnsureDir(Dir);

  Obj := TJsonObject.Create;
  try
    Obj.PutStr('name', Info.Name);
    Obj.PutStr('kind', AppKindToStr(Info.Kind));
    Obj.PutStr('entry', Info.Entry);
    if Info.Run   <> '' then Obj.PutStr('run', Info.Run);
    if Info.Build <> '' then Obj.PutStr('build', Info.Build);
    Win := TJsonObject.Create;
    Win.PutInt('width',  Info.Width);
    Win.PutInt('height', Info.Height);
    if Info.Icon <> '' then Win.PutStr('icon', Info.Icon);
    Obj.PutObject('window', Win);
    WriteFileText(JoinPath(Dir, 'app.json'), Obj.ToJSON);
  finally
    Obj.Free;
  end;
  Result := True;
end;

{ ---------------------------------------------------------------- serving -- }

function IsServableExt(const Ext: string): Boolean;
var
  I: Integer;
  L: string;
begin
  L := LowerCase(Ext);
  for I := Low(ServableExts) to High(ServableExts) do
    if L = ServableExts[I] then Exit(True);
  Result := False;
end;

function ResolveAssetPath(const Project, RelPath: string): string;
var
  Dir, Rel, Full, DirNorm: string;
  Info: TAppInfo;
begin
  Result := '';
  Dir := ProjectAppDir(Project);
  if (Dir = '') or not DirectoryExists(Dir) then Exit;

  Rel := RelPath;
  while (Rel <> '') and (Rel[1] = '/') do
    Delete(Rel, 1, 1);
  if Rel = '' then
  begin
    { Directory request: hand back the manifest's entry document. }
    if not GetApp(Project, Info) then Exit;
    if not AppIsServable(Info) then Exit;
    Rel := Info.Entry;
    if Rel = '' then Rel := 'index.html';
  end;
  if not IsSafeRelPath(Rel) then Exit;
  if not IsServableExt(ExtractFileExt(Rel)) then Exit;
  { The app's state store is data, not an asset: what pasclaw.setJSON
    saved goes out only through the state API, and an export leaves it
    behind for the same reason. Its .json extension would serve it. }
  if SameText(NormalizePathSep(Rel), 'state.json') then Exit;

  Full := JoinPath(Dir, Rel);
  { Second barrier: whatever the path text did, the result must still sit
    inside the app directory. Compares normalised prefixes rather than
    trusting the join. }
  DirNorm := IncludeTrailingPathDelimiter(NormalizePathSep(Dir));
  if not HasPrefix(NormalizePathSep(Full), DirNorm) then Exit;
  if not FileExists(Full) then Exit;
  Result := Full;
end;

function IsSafeAppRelPath(const P: string): Boolean;
begin
  Result := IsSafeRelPath(P);
end;

{ A symbolic link (or, on Windows, any reparse point -- a junction) at
  exactly Path. FindFirst on the bare name rather than a stat call, so it
  reads the same on every target this unit is compiled for; faSymLink in
  the mask is what makes the Unix RTL lstat the entry instead of
  following it. }
function IsLinkEntry(const Path: string): Boolean;
var
  SR: TSearchRec;
begin
  Result := False;
  { faSymLink is flagged platform, but is right on Windows too. }
  {$WARN SYMBOL_PLATFORM OFF}
  if FindFirst(Path, faAnyFile or faSymLink, SR) = 0 then
    try
      Result := (SR.Attr and faSymLink) <> 0;
    finally
      FindClose(SR);
    end;
  {$WARN SYMBOL_PLATFORM ON}
end;

function AppPathCrossesLink(const Project, RelPath: string): Boolean;
var
  Dir, Cur: string;
  Parts: TStringList;
  I: Integer;
begin
  Result := True;
  Dir := ProjectAppDir(Project);
  if Dir = '' then Exit;
  { The folders above app/ are the store's own (projects/<name>); the app
    directory is where a model could have planted one. }
  if IsLinkEntry(ExcludeTrailingPathDelimiter(Dir)) then Exit;
  Parts := SplitToList(RelPath, '/');
  try
    Cur := Dir;
    for I := 0 to Parts.Count - 1 do
    begin
      Cur := JoinPath(Cur, Parts[I]);
      if not FileExists(Cur) and not DirectoryExists(Cur) and
         not IsLinkEntry(Cur) then
        Break;                      { nothing there yet: nothing further can be a link }
      if IsLinkEntry(Cur) then Exit;
    end;
  finally
    Parts.Free;
  end;
  Result := False;
end;

function AppAuthoringRules: string;
begin
  { The whole of what an app author needs, field meanings included: the
    `project` tool hands this out on demand (an app call with just a name,
    a create, a new app's first write) rather than carrying it in every
    turn's tool list, and its schema names the fields bare. Each clause is
    something the gateway enforces or the SDK provides, so a change to
    AppContentSecurityPolicy or AppSDK belongs here too. }
  Result :=
    'App rules: an app lives in projects/<name>/app/, described by app.json. ' +
    'Write it with project action="app" name="<slug>": "files" is a list of ' +
    '{"path": <path inside app/, e.g. index.html>, "content": <its full ' +
    'text>}, and the manifest goes in as fields -- ' +
    'kind, title (the app''s name), entry, window {width,height}, icon (a ' +
    'hint, e.g. Mail), run, build, permissions. Later calls merge, so send ' +
    'only what changed; files you do not name stay as they are, and ' +
    'app.json, state.json and .env are never "files". Kinds, lightest that ' +
    'works first: "page" (one static HTML document, no script at all -- an ' +
    'onclick= attribute counts), "html" (a page with its own scripts; entry ' +
    'defaults to index.html for both), "python" (a program; entry defaults ' +
    'to main.py and run to python3 <entry>; put {port} in run to serve HTTP ' +
    'on a port PasClaw assigns), "fpc" or "delphi" (compiled: give build, ' +
    'e.g. fpc main.pas, which runs before run, and run). page ' +
    'and html apps are served in a sandboxed frame under a strict CSP: ' +
    'nothing loads from another origin (no CDN scripts, styles, fonts or ' +
    'images, no fetch elsewhere), forms cannot post (handle submit in ' +
    'script) and there is no localStorage or cookies -- so write ' +
    'self-contained CSS and JS with system fonts and inline SVG, and vendor ' +
    'a library into the app folder only when one is truly needed. Scripts ' +
    'may be classic or ES modules (<script type="module">, import of the ' +
    'app''s own files by relative path, e.g. import "./game.js"), and fetch() ' +
    'of the app''s own files works; refer to them by relative URL, never ' +
    '/apps/... . To keep ' +
    'data an html app includes <script src="pasclaw.js"></script> and calls ' +
    'await pasclaw.getJSON(key, fallback) / pasclaw.setJSON(key, value); it ' +
    'never calls the PasClaw API itself. A process app declares what it ' +
    'needs in permissions {"network":["host:port"],"env":["NAME"]} (values ' +
    'come from app/.env, which the user writes), and the user confirms ' +
    'before it runs.';
end;

function AssetContentType(const Path: string): string;
var
  E: string;
begin
  E := LowerCase(ExtractFileExt(Path));
  if      (E = '.html') or (E = '.htm') then Result := 'text/html; charset=utf-8'
  else if E = '.css'   then Result := 'text/css; charset=utf-8'
  else if E = '.js'    then Result := 'application/javascript; charset=utf-8'
  else if E = '.json'  then Result := 'application/json; charset=utf-8'
  else if E = '.svg'   then Result := 'image/svg+xml'
  else if E = '.png'   then Result := 'image/png'
  else if (E = '.jpg') or (E = '.jpeg') then Result := 'image/jpeg'
  else if E = '.gif'   then Result := 'image/gif'
  else if E = '.webp'  then Result := 'image/webp'
  else if E = '.ico'   then Result := 'image/x-icon'
  else if E = '.md'    then Result := 'text/markdown; charset=utf-8'
  else if E = '.woff'  then Result := 'font/woff'
  else if E = '.woff2' then Result := 'font/woff2'
  else Result := 'text/plain; charset=utf-8';
end;

function AppSDK(const Project: string): string;
begin
  Result :=
    '/* PasClaw app SDK -- generated per project, served at pasclaw.js. */' + #10 +
    '(function () {' + #10 +
    '  var PROJECT = ' + AnsiQuotedStr(Project, '"') + ';' + #10 +
    '  var framed = (window.parent && window.parent !== window);' + #10 +
    '  var seq = 0, waiting = {};' + #10 +
    '  if (framed) {' + #10 +
    '    window.addEventListener("message", function (e) {' + #10 +
    '      var m = e.data;' + #10 +
    '      if (!m || m.__pasclaw !== "reply" || !waiting[m.id]) return;' + #10 +
    '      var w = waiting[m.id]; delete waiting[m.id];' + #10 +
    '      if (m.error) w.reject(new Error(m.error)); else w.resolve(m.value);' + #10 +
    '    });' + #10 +
    '  }' + #10 +
    '  function ask(op, key, value) {' + #10 +
    '    if (!framed) {' + #10 +
    '      if (op === "read") {' + #10 +
    '        return fetch("/v1/apps/" + PROJECT + "/read/" +' + #10 +
    '                     encodeURIComponent(key) +' + #10 +
    '                     (value ? "?q=" + encodeURIComponent(value) : "")' + #10 +
    '                    ).then(function (r) {' + #10 +
    '          if (!r.ok) throw new Error("http " + r.status);' + #10 +
    '          return r.json().then(function (j) { return j.items || []; });' + #10 +
    '        });' + #10 +
    '      }' + #10 +
    '      if (op === "action") {' + #10 +
    '        return fetch("/v1/apps/" + PROJECT + "/action/" +' + #10 +
    '                     encodeURIComponent(key),' + #10 +
    '                     { method: "POST", body: value || "" })' + #10 +
    '          .then(function (r) { return r.json().then(function (j) {' + #10 +
    '            if (!r.ok) throw new Error(j.error || ("http " + r.status));' + #10 +
    '            return j; }); });' + #10 +
    '      }' + #10 +
    '      var url = "/v1/apps/" + PROJECT + "/state/" + encodeURIComponent(key);' + #10 +
    '      if (op === "get") {' + #10 +
    '        return fetch(url).then(function (r) {' + #10 +
    '          if (!r.ok) throw new Error("http " + r.status);' + #10 +
    '          return r.json().then(function (j) {' + #10 +
    '            return j.exists ? j.value : null; });' + #10 +
    '        });' + #10 +
    '      }' + #10 +
    '      if (op === "set")' + #10 +
    '        return fetch(url, { method: "PUT", body: value }).then(function (r) {' + #10 +
    '          if (!r.ok) throw new Error("http " + r.status); return true; });' + #10 +
    '      return fetch(url, { method: "DELETE" }).then(function () { return true; });' + #10 +
    '    }' + #10 +
    '    var id = ++seq;' + #10 +
    '    return new Promise(function (resolve, reject) {' + #10 +
    '      waiting[id] = { resolve: resolve, reject: reject };' + #10 +
    '      window.parent.postMessage(' + #10 +
    '        { __pasclaw: "state", id: id, op: op, key: key, value: value }, "*");' + #10 +
    (* A state call answers at once; an action may call a model or run a
       workflow for minutes (the gateway bounds the `workflow` action at
       ten), so the frame waits longer for one -- a reply that came after
       its 10 s used to be dropped while the work went on. *)
    '      setTimeout(function () {' + #10 +
    '        if (waiting[id]) { delete waiting[id]; reject(new Error("timeout")); }' + #10 +
    '      }, op === "action" ? 900000 : 10000);' + #10 +
    '    });' + #10 +
    '  }' + #10 +
    '  window.pasclaw = {' + #10 +
    '    project: PROJECT,' + #10 +
    '    /* Raw string value, or null when unset. */' + #10 +
    '    get: function (key) { return ask("get", key); },' + #10 +
    '    set: function (key, value) { return ask("set", key, String(value)); },' + #10 +
    '    remove: function (key) { return ask("del", key); },' + #10 +
    '    /* JSON convenience -- what most apps actually want. */' + #10 +
    '    getJSON: function (key, fallback) {' + #10 +
    '      return ask("get", key).then(function (v) {' + #10 +
    '        if (v === null || v === undefined || v === "") return fallback;' + #10 +
    '        try { return JSON.parse(v); } catch (e) { return fallback; }' + #10 +
    '      }, function () { return fallback; });' + #10 +
    '    },' + #10 +
    '    setJSON: function (key, obj) { return ask("set", key, JSON.stringify(obj)); },' + #10 +
    '    /* Read one of the gateway ALLOWLISTED surfaces: cron, sessions,' + #10 +
    '       providers, pages, projects, memory, notes, skills, tasks, kb,' + #10 +
    '       checkpoints. Returns the items array; anything else is refused' + #10 +
    '       server-side. One surface (kb) takes a query; the rest ignore' + #10 +
    '       it. */' + #10 +
    '    read: function (surface, q) { return ask("read", surface, q); },' + #10 +
    '    /* Run one of the gateway ALLOWLISTED actions for this app. The' + #10 +
    '       optional arg is sent as the JSON request body; the server' + #10 +
    '       decides what each action accepts. Rejects with the server''s' + #10 +
    '       own message so an app can show it rather than "failed". */' + #10 +
    '    action: function (name, arg) {' + #10 +
    '      return ask("action", name,' + #10 +
    '                 arg === undefined ? "" : JSON.stringify(arg));' + #10 +
    '    },' + #10 +
    (* Unsaved-work reporting.

       The desktop reloads an app window after a chat turn changes the
       app -- that is the whole live-preview loop. But a reload throws
       the frame away, and anything the user had typed and not saved
       goes with it. The host cannot see inside: apps are cross-origin
       and sandboxed, which is deliberate, so it has to be TOLD.

       The app does not have to do anything: the listener below marks
       the app dirty on the first keystroke or change, and a successful
       set/setJSON marks it clean again, since persisting through the
       SDK is exactly what "saved" means here. markClean is exposed for
       apps that persist some other way.

       An app that is NOT in a frame has no parent page to tell: the FMX
       desktop shows apps in a window of their own, and an app can be
       opened in a tab. It tells the gateway instead, on its own origin
       like its state calls, and the gateway passes it on to the desktops
       as an app-dirty event. *)
    '    markDirty: function () { dirty(true); },' + #10 +
    '    markClean: function () { dirty(false); }' + #10 +
    '  };' + #10 +
    '  var isDirty = false;' + #10 +
    '  function dirty(v) {' + #10 +
    '    v = !!v;' + #10 +
    '    if (v === isDirty) return;' + #10 +
    '    isDirty = v;' + #10 +
    '    if (framed)' + #10 +
    '      window.parent.postMessage(' + #10 +
    '        { __pasclaw: "dirty", project: PROJECT, dirty: v }, "*");' + #10 +
    '    else' + #10 +
    '      fetch("/v1/apps/" + PROJECT + "/dirty",' + #10 +
    '            { method: "PUT", body: v ? "1" : "0" }).catch(function () {});' + #10 +
    '  }' + #10 +
    '  document.addEventListener("input", function () { dirty(true); }, true);' + #10 +
    '  document.addEventListener("change", function () { dirty(true); }, true);' + #10 +
    '  var _set = window.pasclaw.set;' + #10 +
    '  window.pasclaw.set = function (k, v) {' + #10 +
    '    return _set(k, v).then(function (r) { dirty(false); return r; });' + #10 +
    '  };' + #10 +
    (* What the app throws, for the agent building it (PasClaw.Apps.Errors).
       An app breaks in its window -- an uncaught TypeError that stops a
       game loop, a rejected promise, a console.error, a file that would
       not load -- and the model fixing it never saw any of it: it got the
       user's symptom and the source, and guessed. Each distinct error goes
       out at once; repeats of it (a loop throws sixty times a second) are
       counted and sent as one report every two seconds; at most 30
       distinct ones per load. Every report carries this load's id, and
       the gateway keeps the current load's only, so an error from code
       since replaced goes with the reload that replaced it. Paths are
       made relative to the app's root, whatever folder the page is in
       ("game.js:901:14", "views/list.js:12"). Framed, through the
       page the app sits in (which has the bearer); standalone, to the
       gateway on the app's own origin, like dirty above. *)
    '  var RUN = String(Date.now()) + "-" + Math.random().toString(36).slice(2, 8);' + #10 +
    '  var ROOT = location.href.match(new RegExp("^(.*?/apps/" + PROJECT + "/(?:~[^/]+/)?)"));' + #10 +
    '  var BASE = ROOT ? ROOT[1] : location.href.replace(/[?#].*$/, "").replace(/[^\/]*$/, "");' + #10 +
    '  function rel(s) { s = String(s == null ? "" : s); return BASE ? s.split(BASE).join("") : s; }' + #10 +
    '  function post(o) {' + #10 +
    '    o.run = RUN;' + #10 +
    '    try {' + #10 +
    '      if (framed)' + #10 +
    '        window.parent.postMessage({ __pasclaw: "error", project: PROJECT, report: o }, "*");' + #10 +
    '      else' + #10 +
    '        fetch("/v1/apps/" + PROJECT + "/errors",' + #10 +
    '              { method: "POST", body: JSON.stringify(o) }).catch(function () {});' + #10 +
    '    } catch (x) {}' + #10 +
    '  }' + #10 +
    '  var known = {}, distinct = 0, timer = 0;' + #10 +
    '  function flush() {' + #10 +
    '    timer = 0;' + #10 +
    '    for (var k in known) if (known[k].n > 0) {' + #10 +
    '      var e = known[k].e; e.count = known[k].n; known[k].n = 0; post(e);' + #10 +
    '    }' + #10 +
    '  }' + #10 +
    '  function report(kind, message, source, line, col, stack) {' + #10 +
    '    var e = { kind: kind, message: rel(message).slice(0, 400), source: rel(source),' + #10 +
    '              line: line | 0, col: col | 0, stack: rel(stack).slice(0, 1500) };' + #10 +
    '    var k = kind + "|" + e.message + "|" + e.source + "|" + e.line;' + #10 +
    '    if (known[k]) { known[k].n++; if (!timer) timer = setTimeout(flush, 2000); return; }' + #10 +
    '    if (distinct >= 30) return;' + #10 +
    '    distinct++; known[k] = { e: e, n: 0 }; e.count = 1; post(e);' + #10 +
    '  }' + #10 +
    '  window.addEventListener("error", function (ev) {' + #10 +
    '    var t = ev.target;' + #10 +
    '    if (t && t !== window && (t.src || t.href)) {' + #10 +
    '      report("resource", "failed to load " + rel(t.src || t.href), "", 0, 0, "");' + #10 +
    '      return;' + #10 +
    '    }' + #10 +
    '    var er = ev.error;' + #10 +
    '    report("error", ev.message || (er && er.message) || String(er), ev.filename,' + #10 +
    '           ev.lineno, ev.colno, er && er.stack);' + #10 +
    '  }, true);' + #10 +
    '  window.addEventListener("unhandledrejection", function (ev) {' + #10 +
    '    var r = ev.reason;' + #10 +
    '    report("rejection", r && r.message ? (r.name ? r.name + ": " : "") + r.message : String(r),' + #10 +
    '           "", 0, 0, r && r.stack);' + #10 +
    '  });' + #10 +
    '  var cerr = console.error;' + #10 +
    '  console.error = function () {' + #10 +
    '    try {' + #10 +
    '      var parts = [];' + #10 +
    '      for (var i = 0; i < arguments.length; i++) {' + #10 +
    '        var a = arguments[i];' + #10 +
    '        if (a instanceof Error) parts.push(a.stack || String(a));' + #10 +
    '        else if (a && typeof a === "object") { try { parts.push(JSON.stringify(a)); } catch (x) { parts.push(String(a)); } }' + #10 +
    '        else parts.push(String(a));' + #10 +
    '      }' + #10 +
    '      report("console", parts.join(" "), "", 0, 0, "");' + #10 +
    '    } catch (x) {}' + #10 +
    '    return cerr.apply(console, arguments);' + #10 +
    '  };' + #10 +
    '  post({ load: true });' + #10 +
    '})();' + #10;
end;

{ ------------------------------------------------------------- frame key -- }

const
  FrameKeyHexLen = 32;      { 16 bytes of HMAC-SHA256, as hex }
  FrameSecretLen = 32;

var
  GFrameKeyLock: TCriticalSection;
  GFrameSecret: TBytes;

{ The process's secret, made on first use (Indy serves on worker threads,
  hence the lock). False when there is no random source to make it from:
  a key from a guessable secret would be no key at all. }
function FrameSecret(out Secret: TBytes): Boolean;
begin
  GFrameKeyLock.Enter;
  try
    if Length(GFrameSecret) = 0 then
    begin
      try
        GFrameSecret := GetRandomBytes(FrameSecretLen);
      except
        SetLength(GFrameSecret, 0);
      end;
    end;
    Secret := GFrameSecret;
    Result := Length(Secret) = FrameSecretLen;
  finally
    GFrameKeyLock.Leave;
  end;
end;

function AppFrameKey(const Project: string): string;
var
  Secret: TBytes;
begin
  Result := '';
  if (Project = '') or not FrameSecret(Secret) then Exit;
  Result := Copy(HMACSHA256HexLower(Secret, StringToBytes(Project)), 1,
                 FrameKeyHexLen);
end;

function AppFrameURL(const Project: string): string;
var
  Key: string;
begin
  Key := AppFrameKey(Project);
  if Key = '' then
    Result := '/apps/' + Project + '/'
  else
    Result := '/apps/' + Project + '/~' + Key + '/';
end;

function IsAppFrameKeySegment(const Seg: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (Length(Seg) <> FrameKeyHexLen + 1) or (Seg[1] <> '~') then Exit;
  for I := 2 to Length(Seg) do
    if not CharInSet(Seg[I], ['0'..'9', 'a'..'f', 'A'..'F']) then Exit;
  Result := True;
end;

function AppFrameKeyMatches(const Project, Seg: string): Boolean;
var
  Key: string;
begin
  Result := False;
  if not IsAppFrameKeySegment(Seg) then Exit;
  Key := AppFrameKey(Project);
  if Key = '' then Exit;
  Result := ConstantTimeEqual(Copy(Seg, 2, MaxInt), Key);
end;

procedure SetFrameParentOrigin(const Origin: string);
begin
  GFrameParent := Origin;
end;

procedure SetFrameParentPort(Port: Integer);
begin
  GFrameParentPort := Port;
end;

function SiblingOrigin(const HostHeader: string; Port: Integer): string;
var
  H, Name: string;
  i, P: Integer;
begin
  Result := '';
  H := Trim(HostHeader);
  if (H = '') or (Port <= 0) then Exit;
  { Only what a host[:port] may hold: this goes into a header and a URL. }
  for i := 1 to Length(H) do
    if not CharInSet(H[i], ['A'..'Z', 'a'..'z', '0'..'9', '.', '-', '_',
                            ':', '[', ']']) then
      Exit;
  if H[1] = '[' then
  begin
    P := Pos(']', H);
    if P = 0 then Exit;
    Name := Copy(H, 1, P);
  end
  else
  begin
    P := Pos(':', H);
    if (P > 0) and (Pos(':', Copy(H, P + 1, MaxInt)) > 0) then Exit;
    if P > 0 then Name := Copy(H, 1, P - 1) else Name := H;
  end;
  if (Name = '') or (Name = '[]') then Exit;
  Result := 'http://' + LowerCase(Name) + ':' + IntToStr(Port);
end;

function WithAppSDK(const Html: string): string;
const
  Tag = '<script src="pasclaw.js"></script>';
var
  Low: string;
  P, Q: Integer;
begin
  if Pos('pasclaw.js', Html) > 0 then Exit(Html);
  Low := LowerCase(Html);
  P := Pos('<head', Low);
  if (P > 0) and ((P + 5 > Length(Low)) or CharInSet(Low[P + 5], ['>', ' ', #9, #10, #13])) then
  begin
    Q := Pos('>', Copy(Low, P, MaxInt));
    if Q > 0 then
      Exit(Copy(Html, 1, P + Q - 1) + Tag + Copy(Html, P + Q, MaxInt));
  end;
  P := Pos('<html', Low);
  if P > 0 then
  begin
    Q := Pos('>', Copy(Low, P, MaxInt));
    if Q > 0 then
      Exit(Copy(Html, 1, P + Q - 1) + Tag + Copy(Html, P + Q, MaxInt));
  end;
  Result := Tag + Html;
end;

function AppContentSecurityPolicy(Kind: TAppKind;
                                  const RequestHost: string): string;
var
  Ancestors, Parent: string;
begin
  { Common to both: no plugins, no base-tag rewriting, no foreign framing,
    and no form posts anywhere. Images/styles may be inline or data: URIs. }
  Ancestors := '''self''';
  Parent := SiblingOrigin(RequestHost, GFrameParentPort);
  if Parent = '' then Parent := GFrameParent;
  if Parent <> '' then
    Ancestors := Ancestors + ' ' + Parent;
  Result := 'default-src ''none''; ' +
            'img-src ''self'' data: blob:; ' +
            'style-src ''self'' ''unsafe-inline''; ' +
            'font-src ''self'' data:; ' +
            'base-uri ''none''; form-action ''none''; ' +
            'frame-ancestors ' + Ancestors;
  case Kind of
    akPage:
      { A page is a document. No scripts at all, and no network of any kind --
        everything it shows was baked in when it was generated. }
      Result := Result + '; script-src ''none''; connect-src ''none''';
    akHtml:
      { An app may run its own inline scripts and talk to this gateway (the
        state store) -- and nowhere else. No CDNs, no third-party beacons. }
      Result := Result + '; script-src ''self'' ''unsafe-inline''; ' +
                'connect-src ''self''';
    else
      Result := Result + '; script-src ''none''; connect-src ''none''';
  end;
end;

{ ------------------------------------------------------------ state store -- }

function StatePath(const Project: string): string;
var
  Dir: string;
begin
  Result := '';
  Dir := ProjectAppDir(Project);
  if Dir = '' then Exit;
  Result := JoinPath(Dir, 'state.json');
end;

function LoadState(const Project: string): TJsonObject;
var
  Path: string;
begin
  Result := nil;
  Path := StatePath(Project);
  if (Path = '') or not FileExists(Path) then Exit;
  try
    Result := TJsonObject.Parse(ReadFileText(Path));
  except
    Result := nil;
  end;
end;

{ Keys are namespaced by the app itself, so they may be any short printable
  token -- but they land in a JSON object read by the user, and a key with
  control characters or absurd length is a bug or an attack either way. }
function IsSafeStateKey(const Key: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  if (Key = '') or (Length(Key) > 128) then Exit;
  for I := 1 to Length(Key) do
    if not CharInSet(Key[I], ['a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.', ':']) then
      Exit;
  Result := True;
end;

function StateGet(const Project, Key: string; out Value: string): Boolean;
var
  Obj: TJsonObject;
begin
  Value := '';
  Result := False;
  if not IsSafeStateKey(Key) then Exit;
  Obj := LoadState(Project);
  if Obj = nil then Exit;
  try
    if not Obj.Has(Key) then Exit;
    Value := Obj.GetStr(Key, '');
    Result := True;
  finally
    Obj.Free;
  end;
end;

function StateSet(const Project, Key, Value: string; out Err: string): Boolean;
var
  Obj: TJsonObject;
  Path: string;
begin
  Err := '';
  Result := False;
  Path := StatePath(Project);
  if Path = '' then
  begin
    Err := 'not a project name: ' + Project;
    Exit;
  end;
  if not ProjectExists(Project) then
  begin
    Err := 'no such project: ' + Project;
    Exit;
  end;
  if not IsSafeStateKey(Key) then
  begin
    Err := 'state keys are up to 128 chars of [A-Za-z0-9-_.:]';
    Exit;
  end;
  if Length(Value) > MaxStateValue then
  begin
    Err := 'value too large (limit ' + IntToStr(MaxStateValue div 1024) + ' KiB)';
    Exit;
  end;

  Obj := LoadState(Project);
  if Obj = nil then Obj := TJsonObject.Create;
  try
    Obj.PutStr(Key, Value);
    EnsureDir(ExtractFileDir(Path));
    WriteFileText(Path, Obj.ToJSON);
  finally
    Obj.Free;
  end;
  Result := True;
end;

function StateDelete(const Project, Key: string; out Err: string): Boolean;
var
  Obj: TJsonObject;
  Path: string;
begin
  Err := '';
  Result := False;
  if not IsSafeStateKey(Key) then
  begin
    Err := 'not a valid state key';
    Exit;
  end;
  Path := StatePath(Project);
  if Path = '' then
  begin
    Err := 'not a project name: ' + Project;
    Exit;
  end;
  Obj := LoadState(Project);
  if Obj = nil then Exit(True);   { nothing stored is already deleted }
  try
    Obj.Remove(Key);
    WriteFileText(Path, Obj.ToJSON);
  finally
    Obj.Free;
  end;
  Result := True;
end;

function StateKeys(const Project: string): TStringList;
var
  Obj: TJsonObject;
begin
  Result := TStringList.Create;
  Obj := LoadState(Project);
  if Obj = nil then Exit;
  try
    Result.Free;
    Result := Obj.Keys;
  finally
    Obj.Free;
  end;
end;

{ ------------------------------------------------------------- blueprints -- }

{ Collect app/ files worth shipping: text-ish, small, and never the state
  store. Recurses one level of subdirectories (assets/, src/). }
procedure CollectFiles(const Root, Prefix: string; Files: TJsonArray;
  Depth: Integer);
var
  Rec: TSearchRec;
  Rel, Full, Body: string;
  Item: TJsonObject;
begin
  if Depth > 3 then Exit;
  if FindFirst(JoinPath(Root, '*'), faAnyFile, Rec) = 0 then
    try
      repeat
        if (Rec.Name = '.') or (Rec.Name = '..') then Continue;
        Full := JoinPath(Root, Rec.Name);
        if Prefix = '' then Rel := Rec.Name else Rel := Prefix + '/' + Rec.Name;
        if (Rec.Attr and faDirectory) <> 0 then
        begin
          CollectFiles(Full, Rel, Files, Depth + 1);
          Continue;
        end;
        { The state store is the user's data, not the app. Excluding it is
          what makes a blueprint shareable. }
        if SameText(Rel, 'state.json') then Continue;
        if Rec.Size > MaxBlueprintFile then Continue;
        if not IsServableExt(ExtractFileExt(Rec.Name)) and
           not SameText(ExtractFileExt(Rec.Name), '.py') and
           not SameText(ExtractFileExt(Rec.Name), '.pas') and
           not SameText(ExtractFileExt(Rec.Name), '.dpr') and
           not SameText(ExtractFileExt(Rec.Name), '.lpr') then
          Continue;
        Body := ReadFileText(Full);
        Item := TJsonObject.Create;
        Item.PutStr('path', Rel);
        Item.PutStr('body', Body);
        Files.AddObject(Item);
      until FindNext(Rec) <> 0;
    finally
      FindClose(Rec);
    end;
end;

function ExportBlueprint(const Project: string; out Err: string): string;
var
  Info: TProjectInfo;
  Root, Meta: TJsonObject;
  Files, Tasks: TJsonArray;
  TaskRows: TTaskInfoArray;
  TaskObj: TJsonObject;
  I: Integer;
  AppDir: string;
begin
  Err := '';
  Result := '';
  if not GetProject(Project, Info) then
  begin
    Err := 'no such project: ' + Project;
    Exit;
  end;

  Root := TJsonObject.Create;
  try
    Root.PutStr('blueprint', '1');
    Root.PutStr('name', Info.Name);
    Root.PutStr('title', Info.Title);
    Root.PutStr('description', Info.Description);
    Root.PutStr('exported', NowIsoUtc);

    Files := TJsonArray.Create;
    AppDir := ProjectAppDir(Project);
    if (AppDir <> '') and DirectoryExists(AppDir) then
      CollectFiles(AppDir, '', Files, 0);
    Root.PutArray('files', Files);

    { Task TITLES travel; their status, notes and job history do not. The
      recipient is starting this work, not inheriting someone's progress. }
    Tasks := TJsonArray.Create;
    TaskRows := ListTasks(Project);
    for I := 0 to High(TaskRows) do
    begin
      TaskObj := TJsonObject.Create;
      TaskObj.PutStr('title', TaskRows[I].Title);
      Tasks.AddObject(TaskObj);
    end;
    Root.PutArray('tasks', Tasks);

    Meta := TJsonObject.Create;
    Meta.PutStr('source_workspace_project', Info.Name);
    Root.PutObject('meta', Meta);

    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function ImportBlueprint(const BlueprintJSON, PreferredName: string;
  out Err: string): string;
var
  Root: TJsonObject;
  Files, Tasks: TJsonArray;
  Item: TJsonObject;
  I: Integer;
  Slug, Title, Desc, AppDir, Rel, Full, DirNorm: string;
  Ignored: string;
begin
  Err := '';
  Result := '';
  try
    Root := TJsonObject.Parse(BlueprintJSON);
  except
    on E: Exception do
    begin
      Err := 'blueprint is not valid JSON: ' + E.Message;
      Exit;
    end;
  end;
  try
    if Root.GetStr('blueprint', '') = '' then
    begin
      Err := 'not a blueprint (missing "blueprint" version field)';
      Exit;
    end;
    Title := Root.GetStr('title', Root.GetStr('name', 'Imported App'));
    Desc  := Root.GetStr('description', '');

    Slug := PreferredName;
    if Trim(Slug) = '' then Slug := Root.GetStr('name', '');
    { An import must never overwrite an existing project -- the whole point
      of a blueprint is that the recipient gets their OWN copy. }
    Slug := SanitizeName(Slug);
    if Slug = '' then Slug := 'imported-app';
    if ProjectExists(Slug) then
    begin
      I := 2;
      while ProjectExists(Slug + '-' + IntToStr(I)) do
        Inc(I);
      Slug := Slug + '-' + IntToStr(I);
    end;

    Slug := CreateProject(Title, Slug, Desc, Err);
    if Slug = '' then Exit;

    AppDir := ProjectAppDir(Slug);
    EnsureDir(AppDir);
    DirNorm := IncludeTrailingPathDelimiter(NormalizePathSep(AppDir));

    Files := Root.ChildArray('files');
    if Files <> nil then
      for I := 0 to Files.Count - 1 do
      begin
        Item := Files.ItemObject(I);
        if Item = nil then Continue;
        Rel := Item.GetStr('path', '');
        { A blueprint is a file someone else wrote. Its paths get the same
          treatment as an HTTP request's. }
        if not IsSafeRelPath(Rel) then Continue;
        Full := JoinPath(AppDir, Rel);
        if not HasPrefix(NormalizePathSep(Full), DirNorm) then Continue;
        EnsureDir(ExtractFileDir(Full));
        WriteFileText(Full, Item.GetStr('body', ''));
      end;

    Tasks := Root.ChildArray('tasks');
    if Tasks <> nil then
      for I := 0 to Tasks.Count - 1 do
      begin
        Item := Tasks.ItemObject(I);
        if Item = nil then Continue;
        if Trim(Item.GetStr('title', '')) = '' then Continue;
        CreateTask(Slug, Item.GetStr('title', ''), '', Ignored);
      end;

    Result := Slug;
  finally
    Root.Free;
  end;
end;

initialization
  GFrameKeyLock := TCriticalSection.Create;

finalization
  FreeAndNil(GFrameKeyLock);

end.
