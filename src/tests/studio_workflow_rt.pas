program studio_workflow_rt;
(*
  Studio's side of the workflow round trip (studio_workflow_roundtrip_e2e.js):
  read a workflow spec from the file named first, take it through what
  Studio's editor does with it -- the editor's fields (WfDocFromSpec), then
  the body its Save sends (WfSpecFromDoc, keeping the id) -- and print
  that body. The e2e posts it to the gateway and opens it in the web UI.

  usage: studio_workflow_rt <spec.json>
*)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes, PasclawWorkflowEdit;

var
  Doc: TWfDoc;
  Err: string;
  Json: string;
  L: TStringList;
begin
  if ParamCount < 1 then
  begin
    WriteLn(ErrOutput, 'usage: studio_workflow_rt <spec.json>');
    Halt(2);
  end;
  L := TStringList.Create;
  try
    L.LoadFromFile(ParamStr(1));
    if not WfDocFromSpec(L.Text, Doc) then
    begin
      WriteLn(ErrOutput, 'not a JSON object');
      Halt(1);
    end;
  finally
    L.Free;
  end;
  if not WfSpecFromDoc(Doc, True, Json, Err) then
  begin
    WriteLn(ErrOutput, Err);
    Halt(1);
  end;
  WriteLn(Json);
end.
