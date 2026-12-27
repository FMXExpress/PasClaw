unit PasClaw.Client.OverlaySettings;
(*
  The three settings of what the person sees of the agent on a client's
  screen -- the agent's pointer, the pause when the person uses the mouse
  or keyboard, the corner stop -- for a client that has no Settings page of
  its own (the FMX Desktop's "This computer" panel).

  They live in the gateway's config.json ("computer_use": {"pointer",
  "takeover", "corner_stop"}), and their labels and descriptions come from
  the same generated schema Studio's Settings draws (the web UI's
  SET_SECTIONS, PasClaw.Client.SettingsSchema), so the three clients say
  the same thing. UI-free: tested under Free Pascal.
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

const
  CUOverlayKeyCount = 3;
  CUOverlayKeys: array[0..CUOverlayKeyCount - 1] of string = (
    'computer_use.pointer', 'computer_use.takeover', 'computer_use.corner_stop');

type
  TCUOverlayValues = array[0..CUOverlayKeyCount - 1] of Boolean;

{ The setting's label and description, as Settings shows them. }
function CUOverlayCaption(I: Integer): string;
function CUOverlayHint(I: Integer): string;
(* The three as config.json (GET /v1/config?source=file) says, each its
   default where the file leaves it out. False when the text is not a
   config. *)
function CUOverlayRead(const ConfigText: string; out V: TCUOverlayValues): Boolean;
(* config.json with setting I turned on or off, the rest as it was: the
   body of a PUT /v1/config. False with Err. *)
function CUOverlaySet(const ConfigText: string; I: Integer; Value: Boolean;
  out Merged, Err: string): Boolean;

implementation

uses
  SysUtils,
  PasClaw.Client.SettingsSchema;

function CUOverlayCaption(I: Integer): string;
var
  F: Integer;
begin
  Result := '';
  if (I < 0) or (I >= CUOverlayKeyCount) then Exit;
  F := SsFindField(CUOverlayKeys[I]);
  if F >= 0 then Result := SS_FIELDS[F].Caption else Result := CUOverlayKeys[I];
end;

function CUOverlayHint(I: Integer): string;
var
  F: Integer;
begin
  Result := '';
  if (I < 0) or (I >= CUOverlayKeyCount) then Exit;
  F := SsFindField(CUOverlayKeys[I]);
  if F >= 0 then Result := SS_FIELDS[F].Desc;
end;

function CUOverlayRead(const ConfigText: string; out V: TCUOverlayValues): Boolean;
var
  C: TSsConfig;
  I, F: Integer;
begin
  for I := 0 to CUOverlayKeyCount - 1 do V[I] := True;
  C := TSsConfig.Create;
  try
    Result := C.Load(ConfigText);
    if not Result then Exit;
    for I := 0 to CUOverlayKeyCount - 1 do
    begin
      F := SsFindField(CUOverlayKeys[I]);
      if F >= 0 then V[I] := C.ValueText(F) <> 'false';
    end;
  finally
    C.Free;
  end;
end;

function CUOverlaySet(const ConfigText: string; I: Integer; Value: Boolean;
  out Merged, Err: string): Boolean;
var
  E: TSsEdits;
begin
  Merged := '';
  Err := '';
  if (I < 0) or (I >= CUOverlayKeyCount) then
  begin
    Err := 'no such setting';
    Exit(False);
  end;
  E := TSsEdits.Create;
  try
    if Value then E.Put(CUOverlayKeys[I], 'true') else E.Put(CUOverlayKeys[I], 'false');
    Result := E.Apply(ConfigText, Merged, Err);
  finally
    E.Free;
  end;
end;

end.
