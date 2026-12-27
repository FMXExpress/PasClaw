unit PasclawSearchUpdate;
(*
  PasclawSearchUpdate - two of Studio's gateway conversations that need no
  FMX, kept out of MasterDetail.pas so FPC can test them
  (make test-studio-workflow builds this too):

    - the sessions column's search inside messages, as the web UI does it
      (webui.html sessionSearchSet / renderSessions / sessionRow): titles
      filter at once; from two characters on, GET /v1/sessions/search
      ?k=30&q= finds chats by what was said in them, one hit per chat with
      its best message's snippet (the match in [ ]) and how many of its
      messages matched. A chat already listed by its title is not listed
      again; one the list does not have is left out;
    - Settings' updates, as the web UI's updCheck / updInstall /
      updRestart: GET /v1/update says what is out, POST /v1/update
      installs it on the machine PasClaw runs on (after the same
      question), POST /v1/update/restart (202) starts the new binary.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

const
  SESSION_SEARCH_MIN = 2;
  SESSION_SEARCH_K = 30;

type
  TSessionHit = record
    Id: string;
    Title: string;
    Snippet: string;   { as the gateway sends it: the match in [ ] }
    Matches: Integer;
    More: Boolean;     { matches_more: at least Matches }
  end;
  TSessionHits = array of TSessionHit;

  TUpdateCheck = record
    Ok: Boolean;        { the gateway answered without an error }
    Error: string;
    Current: string;
    Latest: string;
    Available: Boolean;
    CanInstall: Boolean;
    Blocker: string;
    ReleaseUrl: string;
    Asset: string;
  end;

  TUpdateInstall = record
    Ok: Boolean;
    Error: string;
    Version: string;
    Installer: Boolean;  { the installer opened on that machine }
    Restart: Boolean;    { POST /v1/update/restart runs it }
  end;

{ ---- search ---- }
{ The query as the web keeps it: trimmed, lower case. }
function SessionSearchQuery(const Typed: string): string;
{ Ask the gateway (else titles alone filter). }
function SessionSearchAsks(const Query: string): Boolean;
function SessionSearchPath(const Query: string): string;
function SessionTitleMatches(const Title, Query: string): Boolean;
function ParseSessionHits(const Body: string): TSessionHits;
{ Hits for chats in Known and not in Shown, in the gateway's order, each
  chat once. }
function SessionHitsToShow(const Hits: TSessionHits;
  const Known, Shown: array of string): TSessionHits;
{ The snippet as plain text, the match kept in quotes: 'the "word" said'. }
function SessionSnippetText(const Snippet: string): string;
{ A hit's line: "3x  ..." when more than one message matched (3+x when
  there are more), then the snippet. }
function SessionHitLine(const Hit: TSessionHit): string;
{ The count under the box while searching, the web's #session-count. }
function SessionSearchCount(TitleShown, Total, InMessages: Integer): string;

{ ---- updates ---- }
function ParseUpdateCheck(Status: Integer; const Body: string): TUpdateCheck;
{ What Check for updates says: Manual (the button) says it either way;
  the check on opening Settings says something only when there is a
  newer release. }
function UpdateCheckText(const C: TUpdateCheck; Manual: Boolean): string;
function UpdateInstallQuestion(const C: TUpdateCheck): string;
function ParseUpdateInstall(Status: Integer; const Body: string): TUpdateInstall;
function UpdateInstallText(const R: TUpdateInstall): string;
function UpdateRestartFailText(Status: Integer; const Body: string): string;

implementation

uses
  {$IFDEF FPC}SysUtils{$ELSE}System.SysUtils{$ENDIF}, PasClaw.JSON;

function UrlEnc(const S: string): string;
var
  B: TBytes;
  I: Integer;
begin
  Result := '';
  B := TEncoding.UTF8.GetBytes(S);
  for I := 0 to High(B) do
    if CharInSet(Char(B[I]), ['A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '~']) then
      Result := Result + Char(B[I])
    else
      Result := Result + '%' + IntToHex(B[I], 2);
end;

function SessionSearchQuery(const Typed: string): string;
begin
  Result := LowerCase(Trim(Typed));
end;

function SessionSearchAsks(const Query: string): Boolean;
begin
  Result := Length(Query) >= SESSION_SEARCH_MIN;
end;

function SessionSearchPath(const Query: string): string;
begin
  Result := '/v1/sessions/search?k=' + IntToStr(SESSION_SEARCH_K) + '&q=' +
    UrlEnc(Query);
end;

function SessionTitleMatches(const Title, Query: string): Boolean;
var
  T: string;
begin
  T := Title;
  if T = '' then
    T := '(untitled)';
  Result := (Query = '') or (Pos(Query, LowerCase(T)) > 0);
end;

function ParseSessionHits(const Body: string): TSessionHits;
var
  Arr: TJsonArray;
  H: TSessionHit;
  I: Integer;
  Item: TJsonObject;
  Root: TJsonObject;
begin
  SetLength(Result, 0);
  Root := JsonTryParse(Body);
  if Root = nil then
    Exit;
  try
    Arr := Root.ChildArray('hits');
    if Arr = nil then
      Exit;
    for I := 0 to Arr.Count - 1 do
    begin
      Item := Arr.ItemObject(I);
      if Item = nil then
        Continue;
      H.Id := Item.GetStr('id', '');
      if H.Id = '' then
        Continue;
      H.Title := Item.GetStr('title', '');
      H.Snippet := Item.GetStr('snippet', '');
      H.Matches := Integer(Item.GetInt('matches', 1));
      H.More := Item.GetBool('matches_more', False);
      SetLength(Result, Length(Result) + 1);
      Result[High(Result)] := H;
    end;
  finally
    Root.Free;
  end;
end;

function InList(const A: array of string; const S: string): Boolean;
var
  I: Integer;
begin
  Result := False;
  for I := 0 to High(A) do
    if A[I] = S then
      Exit(True);
end;

function SessionHitsToShow(const Hits: TSessionHits;
  const Known, Shown: array of string): TSessionHits;
var
  I: Integer;
  J: Integer;
  Dup: Boolean;
begin
  SetLength(Result, 0);
  for I := 0 to High(Hits) do
  begin
    if (not InList(Known, Hits[I].Id)) or InList(Shown, Hits[I].Id) then
      Continue;
    Dup := False;
    for J := 0 to High(Result) do
      if Result[J].Id = Hits[I].Id then
      begin
        Dup := True;
        Break;
      end;
    if Dup then
      Continue;
    SetLength(Result, Length(Result) + 1);
    Result[High(Result)] := Hits[I];
  end;
end;

function SessionSnippetText(const Snippet: string): string;
var
  C: Char;
  I: Integer;
  Close: Integer;
begin
  { the web's /\[([^\[\]]*)\]/g -> <mark>: a bracket pair with no bracket
    inside it is a match; any other bracket stays as written }
  Result := '';
  I := 1;
  while I <= Length(Snippet) do
  begin
    C := Snippet[I];
    if C = '[' then
    begin
      Close := I + 1;
      while (Close <= Length(Snippet)) and
        not CharInSet(Snippet[Close], ['[', ']']) do
        Inc(Close);
      if (Close <= Length(Snippet)) and (Snippet[Close] = ']') then
      begin
        Result := Result + '"' + Copy(Snippet, I + 1, Close - I - 1) + '"';
        I := Close + 1;
        Continue;
      end;
    end;
    if CharInSet(C, [#10, #13, #9]) then
      C := ' ';
    Result := Result + C;
    Inc(I);
  end;
  Result := Trim(Result);
end;

function SessionHitLine(const Hit: TSessionHit): string;
begin
  Result := SessionSnippetText(Hit.Snippet);
  if Hit.Matches > 1 then
  begin
    if Hit.More then
      Result := IntToStr(Hit.Matches) + '+x  ' + Result
    else
      Result := IntToStr(Hit.Matches) + 'x  ' + Result;
  end;
end;

function SessionSearchCount(TitleShown, Total, InMessages: Integer): string;
begin
  if TitleShown + InMessages = 0 then
    Exit('No matches');
  Result := IntToStr(TitleShown) + ' of ' + IntToStr(Total);
  if Total = 1 then
    Result := Result + ' chat'
  else
    Result := Result + ' chats';
  if InMessages > 0 then
    Result := Result + ', ' + IntToStr(InMessages) + ' more in messages';
end;

{ ---- updates ---- }

function ParseUpdateCheck(Status: Integer; const Body: string): TUpdateCheck;
var
  Root: TJsonObject;
begin
  Result := Default(TUpdateCheck);
  Root := JsonTryParse(Body);
  try
    if Root = nil then
    begin
      Result.Error := 'HTTP ' + IntToStr(Status);
      Exit;
    end;
    Result.Error := Root.GetStr('error', '');
    if (Result.Error = '') and ((Status < 200) or (Status > 299)) then
      Result.Error := 'HTTP ' + IntToStr(Status);
    Result.Ok := Result.Error = '';
    Result.Current := Root.GetStr('current', '');
    Result.Latest := Root.GetStr('latest', '');
    Result.Available := Root.GetBool('available', False);
    Result.CanInstall := Root.GetBool('can_install', False);
    Result.Blocker := Root.GetStr('blocker', '');
    Result.ReleaseUrl := Root.GetStr('release_url', '');
    Result.Asset := Root.GetStr('asset', '');
  finally
    Root.Free;
  end;
end;

function UpdateCheckText(const C: TUpdateCheck; Manual: Boolean): string;
begin
  Result := '';
  if not C.Ok then
  begin
    if Manual then
      Result := 'Couldn''t check for updates: ' + C.Error;
    Exit;
  end;
  if not C.Available then
  begin
    if Manual then
      Result := 'PasClaw ' + C.Current + ' is up to date (the latest release ' +
        'is ' + C.Latest + ').';
    Exit;
  end;
  Result := 'PasClaw ' + C.Latest + ' is out - this is ' + C.Current + '.';
  if (not C.CanInstall) and (C.Blocker <> '') then
    Result := Result + ' It is not installed from here: ' + C.Blocker + '.';
end;

function UpdateInstallQuestion(const C: TUpdateCheck): string;
var
  What: string;
begin
  What := C.Asset;
  if What = '' then
    What := 'the release';
  Result := 'Install PasClaw ' + C.Latest + ' on the machine PasClaw runs on?' +
    #10#10 + 'It downloads ' + What + ' and checks its sha256. On Linux ' +
    'PasClaw then needs a restart, which stops any turn that is running.';
end;

function ParseUpdateInstall(Status: Integer; const Body: string): TUpdateInstall;
var
  Root: TJsonObject;
begin
  Result := Default(TUpdateInstall);
  Root := JsonTryParse(Body);
  try
    if Root = nil then
    begin
      Result.Error := 'no answer';
      Exit;
    end;
    Result.Ok := (Status >= 200) and (Status <= 299) and Root.GetBool('ok', False);
    Result.Error := Root.GetStr('error', '');
    if (not Result.Ok) and (Result.Error = '') then
      Result.Error := 'HTTP ' + IntToStr(Status);
    Result.Version := Root.GetStr('version', '');
    Result.Installer := Root.GetBool('installer', False);
    Result.Restart := Root.GetBool('restart', False);
  finally
    Root.Free;
  end;
end;

function UpdateInstallText(const R: TUpdateInstall): string;
begin
  if not R.Ok then
    Exit('The update was not installed: ' + R.Error + '.');
  Result := 'Installed PasClaw ' + R.Version + '. ';
  if R.Installer then
    Result := Result + 'The installer is open on the machine PasClaw runs ' +
      'on: finish it there.'
  else if R.Restart then
    Result := Result + 'Restart PasClaw to run it. A turn running now is ' +
      'stopped.'
  else
    Result := Result + 'Restart PasClaw the way you started it to run it.';
end;

function UpdateRestartFailText(Status: Integer; const Body: string): string;
var
  Msg: string;
  Root: TJsonObject;
begin
  Msg := 'no answer';
  Root := JsonTryParse(Body);
  try
    if (Root <> nil) and (Root.GetStr('error', '') <> '') then
      Msg := Root.GetStr('error', '')
    else if Status > 0 then
      Msg := 'HTTP ' + IntToStr(Status);
  finally
    Root.Free;
  end;
  Result := 'PasClaw did not restart: ' + Msg + '.';
end;

end.
