(*
  PasClaw.Gateway.ConfigApply -- what a PUT /v1/config applied now, and
  what waits for a restart.

  The gateway applies part of a saved config at once: the provider, model
  and fallback chain (when the new provider builds), reading aloud,
  dictation and reply sounds (read per request), the ask-before level and
  execute_code's default language (read per tool call), the thinking level
  (read per turn), the step limit and its wrap-up (the next turn), the
  computer-use
  switches (the screen tools come and go), MCP servers (per server, the
  answer's "mcp" says which), and the crons and nightly maintenance (the
  scheduler watches config.json). Everything else is read once at start.

  ConfigChangeSplit compares the config.json the save replaced with the one
  it wrote, key by key down to the leaves, and sorts each key that changed
  into one of the two lists. Pure: the gateway's HandleConfigWrite gives it
  the two texts and whether the provider swap went through.
*)
unit PasClaw.Gateway.ConfigApply;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes;

type
  TConfigApplyKind = (cakRestart, cakLive, cakProvider, cakMCP);

{ How a changed key applies: cakLive now, cakProvider now when the provider
  swap went through, cakMCP per server (reported apart), cakRestart at the
  next start. Path is dotted: "tts.engine", "computer_use.enabled". }
function ConfigApplyKindOf(const Path: string): TConfigApplyKind;

{ The keys that differ between OldJSON and NewJSON (both config.json
  texts), split into what applied now and what waits for a restart.
  Objects are compared key by key; anything else (arrays included) as a
  whole. MCP servers are left out of both: the answer's "mcp" covers them.
  ProviderApplied: the provider swap went through, so its keys are live.
  True when a provider key changed. }
function ConfigChangeSplit(const OldJSON, NewJSON: string; ProviderApplied: Boolean;
  Live, Restart: TStrings): Boolean;

{ L as a JSON array of strings }
function JsonStrArray(L: TStrings): string;

{ The note a save answers with, from the two lists. }
function ConfigApplyNote(Live, Restart: TStrings; ProviderApplied, ProviderChanged: Boolean): string;

implementation

uses
  PasClaw.JSON;

const
  { applied by the provider swap (ApplyProviderConfig) }
  ProviderKeys: array[0..9] of string = (
    'default_provider', 'default_model', 'providers', 'fallbacks', 'fallback_models',
    'auto_router', 'anthropic_server_tools', 'openai_server_tools', 'gemini_server_tools',
    'relay_wait_timeout_ms');
  { read per request or per tool call, or applied by HandleConfigWrite itself }
  LiveKeys: array[0..13] of string = (
    'tts', 'stt', 'sounds', 'permissions_ask_before', 'execute_code.default_lang',
    { the next-prompt guess: /v1/suggest reads it on every call }
    'prompt_suggestions',
    'computer_use.enabled', 'computer_use.control',
    { the thinking level: read where each turn's options are made }
    'thinking',
    { the step limit and its wrap-up: the next turn runs with them }
    'max_iterations', 'max_iterations_wrapup',
    { the cron scheduler reloads config.json when it changes }
    'crons', 'maintenance.auto', 'maintenance.at');

{ Path is Key, or under it }
function Under(const Path, Key: string): Boolean;
begin
  Result := (Path = Key) or ((Length(Path) > Length(Key)) and
    (Copy(Path, 1, Length(Key) + 1) = Key + '.'));
end;

function ConfigApplyKindOf(const Path: string): TConfigApplyKind;
var
  K: string;
begin
  if Under(Path, 'mcp_servers') then Exit(cakMCP);
  for K in ProviderKeys do
    if Under(Path, K) then Exit(cakProvider);
  for K in LiveKeys do
    if Under(Path, K) then Exit(cakLive);
  Result := cakRestart;
end;

function IsObjectText(const S: string): Boolean;
begin
  Result := (S <> '') and (TrimLeft(S)[1] = '{');
end;

procedure Walk(OldObj, NewObj: TJsonObject; const Pre: string; Changed: TStrings);
var
  Keys: TStringList;
  L: TStringList;
  I: Integer;
  K, P, A, B: string;
  OA, OB: TJsonObject;
begin
  Keys := TStringList.Create;
  try
    Keys.Sorted := True;
    Keys.Duplicates := dupIgnore;
    Keys.CaseSensitive := True;
    if OldObj <> nil then
    begin
      L := OldObj.Keys;
      try Keys.AddStrings(L); finally L.Free; end;
    end;
    if NewObj <> nil then
    begin
      L := NewObj.Keys;
      try Keys.AddStrings(L); finally L.Free; end;
    end;
    for I := 0 to Keys.Count - 1 do
    begin
      K := Keys[I];
      if Pre = '' then P := K else P := Pre + '.' + K;
      A := '';
      B := '';
      if OldObj <> nil then A := OldObj.GetRaw(K, '');
      if NewObj <> nil then B := NewObj.GetRaw(K, '');
      if A = B then Continue;
      { an object on either side (the other an object or absent): its keys }
      if (IsObjectText(A) or (A = '')) and (IsObjectText(B) or (B = '')) and
         (IsObjectText(A) or IsObjectText(B)) then
      begin
        OA := nil;
        OB := nil;
        try
          if OldObj <> nil then OA := OldObj.ChildObject(K);
          if NewObj <> nil then OB := NewObj.ChildObject(K);
          Walk(OA, OB, P, Changed);
        finally
          OA.Free;
          OB.Free;
        end;
      end
      else
        Changed.Add(P);
    end;
  finally
    Keys.Free;
  end;
end;

function ConfigChangeSplit(const OldJSON, NewJSON: string; ProviderApplied: Boolean;
  Live, Restart: TStrings): Boolean;
var
  OldObj, NewObj: TJsonObject;
  Changed: TStringList;
  I: Integer;
begin
  Result := False;
  OldObj := nil;
  NewObj := nil;
  Changed := TStringList.Create;
  try
    try OldObj := TJsonObject.Parse(OldJSON); except OldObj := nil; end;
    try NewObj := TJsonObject.Parse(NewJSON); except NewObj := nil; end;
    Walk(OldObj, NewObj, '', Changed);
    for I := 0 to Changed.Count - 1 do
      case ConfigApplyKindOf(Changed[I]) of
        cakLive: Live.Add(Changed[I]);
        cakProvider:
          begin
            Result := True;
            if ProviderApplied then Live.Add(Changed[I]) else Restart.Add(Changed[I]);
          end;
        cakRestart: Restart.Add(Changed[I]);
        cakMCP: ;   { the answer's "mcp" }
      end;
  finally
    Changed.Free;
    OldObj.Free;
    NewObj.Free;
  end;
end;

function JsonStrArray(L: TStrings): string;
var
  I: Integer;
begin
  Result := '[';
  for I := 0 to L.Count - 1 do
  begin
    if I > 0 then Result := Result + ',';
    Result := Result + '"' + JsonEscape(L[I]) + '"';
  end;
  Result := Result + ']';
end;

function ListText(L: TStrings): string;
const
  Most = 8;
var
  I: Integer;
begin
  Result := '';
  for I := 0 to L.Count - 1 do
  begin
    if I = Most then
    begin
      Result := Result + Format(' and %d more', [L.Count - Most]);
      Break;
    end;
    if I > 0 then Result := Result + ', ';
    Result := Result + L[I];
  end;
end;

function ConfigApplyNote(Live, Restart: TStrings; ProviderApplied, ProviderChanged: Boolean): string;
begin
  Result := 'saved';
  if Live.Count > 0 then
    Result := Result + ' -- applied now: ' + ListText(Live);
  if Restart.Count > 0 then
    Result := Result + ' -- after a restart: ' + ListText(Restart);
  if ProviderChanged and not ProviderApplied then
    Result := Result + ' (the provider could not be switched live: the gateway log says why)';
end;

end.
