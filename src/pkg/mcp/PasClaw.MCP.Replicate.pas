unit PasClaw.MCP.Replicate;

(* Replicate's speech models through the Replicate MCP server.

   Replicate's MCP server signs in with OAuth, so a PasClaw can have
   Replicate connected -- the agent runs models with it -- and no API key
   anywhere. Reading aloud and dictation only knew the API key and said
   "needs a Replicate API key" on such a setup. This unit lets them run a
   prediction through the connected server instead: create_predictions,
   then get_predictions until it is finished.

   The gateway calls InstallReplicateMCPSpeech once; the speech units
   reach it through the two hooks in PasClaw.Speech.Providers and do not
   depend on MCP themselves. *)

{$IFDEF FPC}{$mode delphi}{$H+}{$ENDIF}

interface

procedure InstallReplicateMCPSpeech;

{ the name of a connected Replicate MCP server, '' when there is none }
function ReplicateMCPServerName: string;

implementation

uses
  SysUtils, Classes, DateUtils,
  PasClaw.JSON,
  PasClaw.MCP.Bridge,
  PasClaw.Speech.Providers;

function ReplicateMCPServerName: string;
var
  St: TMCPServerStatusArray;
  I: Integer;
begin
  Result := '';
  St := MCPServerStatuses;
  { the one named replicate first, then one that says it is Replicate }
  for I := 0 to High(St) do
    if (St[I].State = 'ready') and SameText(St[I].Name, 'replicate') then Exit(St[I].Name);
  for I := 0 to High(St) do
    if (St[I].State = 'ready') and
       ((Pos('replicate', LowerCase(St[I].Name)) > 0) or (Pos('replicate', LowerCase(St[I].ServerName)) > 0)) then
      Exit(St[I].Name);
end;

function Ready: Boolean;
begin
  Result := ReplicateMCPServerName <> '';
end;

{ The prediction object out of a tool result: the structured result when the
  server gave one, else its text when that is JSON. }
function PredictionOf(const ResultText, ResultJSON: string; out Id, State: string): string;
var
  O, Sub: TJsonObject;
  Cand: array[0..1] of string;
  I: Integer;
begin
  Result := '';
  Id := ''; State := '';
  Cand[0] := ResultJSON; Cand[1] := ResultText;
  for I := 0 to 1 do
  begin
    if Trim(Cand[I]) = '' then Continue;
    O := JsonTryParse(Cand[I]);
    if O = nil then Continue;
    try
      Sub := O.ChildObject('structuredContent');
      if Sub <> nil then
      try
        if (Sub.GetStr('status', '') <> '') or (Sub.GetStr('id', '') <> '') then
        begin
          Id := Sub.GetStr('id', ''); State := Sub.GetStr('status', '');
          Exit(Sub.ToJSON);
        end;
      finally
        Sub.Free;
      end;
      if (O.GetStr('status', '') <> '') or (O.GetStr('id', '') <> '') or (O.GetStr('error', '') <> '') then
      begin
        Id := O.GetStr('id', ''); State := O.GetStr('status', '');
        Exit(Cand[I]);
      end;
    finally
      O.Free;
    end;
  end;
end;

function Finished(const State: string): Boolean;
begin
  Result := (State = 'succeeded') or (State = 'failed') or (State = 'canceled') or (State = 'aborted');
end;

(* A community model is run by a version id, not by its name (only
   Replicate's official models take the bare name). The current one, asked
   of the server's get_models; '' when it does not say. *)
function LatestVersion(const Server, Model: string): string;
var
  O, Sub, Ver: TJsonObject;
  Args, Txt, Js, E: string;
  Cand: array[0..1] of string;
  I, P: Integer;
begin
  Result := '';
  P := Pos('/', Model);
  if P = 0 then Exit;
  O := TJsonObject.Create;
  try
    O.PutStr('model_owner', Copy(Model, 1, P - 1));
    O.PutStr('model_name', Copy(Model, P + 1, MaxInt));
    Args := O.ToJSON;
  finally
    O.Free;
  end;
  if not MCPCallStructured(Server + '__get_models', Args, Txt, Js, E) then Exit;
  Cand[0] := Js; Cand[1] := Txt;
  for I := 0 to 1 do
  begin
    if Trim(Cand[I]) = '' then Continue;
    O := JsonTryParse(Cand[I]);
    if O = nil then Continue;
    try
      Sub := O.ChildObject('structuredContent');
      try
        if Sub <> nil then Ver := Sub.ChildObject('latest_version')
        else Ver := O.ChildObject('latest_version');
        if Ver <> nil then
        try
          Result := Ver.GetStr('id', '');
        finally
          Ver.Free;
        end;
      finally
        Sub.Free;
      end;
    finally
      O.Free;
    end;
    if Result <> '' then Exit;
  end;
end;

function Run(const Version, InputJSON: string; TimeoutSec: Integer;
  out Prediction, Err: string): Boolean;
var
  Server, Args, Txt, Js, E, Id, State, P, Ver: string;
  O: TJsonObject;
  Start: TDateTime;
begin
  Result := False;
  Prediction := '';
  Err := '';
  Server := ReplicateMCPServerName;
  if Server = '' then
  begin
    Err := 'no Replicate MCP server is connected and signed in.';
    Exit;
  end;
  (* "@latest:owner/name" asks for that model's current version; when the
     server will not say, the name itself is tried *)
  Ver := Version;
  if Copy(Ver, 1, 8) = ReplicateLatestPrefix then
  begin
    Ver := Copy(Ver, 9, MaxInt);
    P := LatestVersion(Server, Ver);
    if P <> '' then Ver := P;
  end;
  O := TJsonObject.Create;
  try
    O.PutStr('version', Ver);
    Args := O.ToJSON;
  finally
    O.Free;
  end;
  (* the input as given, spliced in after the version *)
  P := Trim(InputJSON);
  if P = '' then P := '{}';
  Args := Copy(Args, 1, LastDelimiter('}', Args) - 1) + ',"input":' + P + '}';
  if not MCPCallStructured(Server + '__create_predictions', Args, Txt, Js, E) then
  begin
    Err := E;
    Exit;
  end;
  P := PredictionOf(Txt, Js, Id, State);
  if P = '' then
  begin
    Err := 'it answered without a prediction: ' + Copy(Trim(Txt), 1, 200);
    Exit;
  end;
  Start := Now;
  while not Finished(State) do
  begin
    if (Id = '') or (SecondsBetween(Now, Start) >= TimeoutSec) then Break;
    Sleep(1000);
    O := TJsonObject.Create;
    try
      O.PutStr('prediction_id', Id);
      Args := O.ToJSON;
    finally
      O.Free;
    end;
    if not MCPCallStructured(Server + '__get_predictions', Args, Txt, Js, E) then
    begin
      Err := E;
      Exit;
    end;
    Js := PredictionOf(Txt, Js, E, State);
    if Js = '' then Break;
    P := Js;
  end;
  Prediction := P;
  Result := True;
end;

procedure InstallReplicateMCPSpeech;
begin
  ReplicateMCPReady := Ready;
  ReplicateMCPRun := Run;
end;

end.
