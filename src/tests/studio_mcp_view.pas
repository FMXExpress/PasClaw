program studio_mcp_view;
(* Studio's MCP tab without FMX, for studio_mcp_e2e.py: what the Tool page's
   form makes of a tool's schema, and what the Result page draws from a
   real gateway's tools/call answer.

     studio_mcp_view form <schema-file> <args-file>
       fields=<n>, then problem=<path: msg> lines, then json=<arguments>
     studio_mcp_view result <response-file> <http-status>
       headline=<text> error=<0|1>, then a line a block:
       block=<kind>|<title>|<mime>|<uri>|<first line of its text>|<bytes> *)

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

uses
  SysUtils, Classes, PasclawMcpForm, PasclawPresets;

function FileText(const Path: string): string;
var
  L: TStringList;
begin
  L := TStringList.Create;
  try
    L.LoadFromFile(Path);
    Result := L.Text;
  finally
    L.Free;
  end;
end;

const
  KIND_NAMES: array[TMcpBlockKind] of string = ('text', 'json', 'image',
    'audio', 'resource', 'link', 'structured', 'error', 'other');

var
  B: TBytes;
  Form: TSfForm;
  I: Integer;
  Problem: string;
  Problems: TStringList;
  S: string;
  V: TMcpResultView;
begin
  if (ParamCount = 3) and (ParamStr(1) = 'form') then
  begin
    Form := TSfForm.Create(FileText(ParamStr(2)));
    Problems := TStringList.Create;
    try
      WriteLn('fields=', Form.FieldCount);
      if not Form.LoadJson(FileText(ParamStr(3)), Problem) then
        WriteLn('load=', Problem);
      S := Form.ToJson(Problems);
      for I := 0 to Problems.Count - 1 do
        WriteLn('problem=', Problems[I]);
      WriteLn('json=', S);
    finally
      Problems.Free;
      Form.Free;
    end;
  end
  else if (ParamCount = 3) and (ParamStr(1) = 'result') then
  begin
    V := McpResultView(FileText(ParamStr(2)), StrToIntDef(ParamStr(3), 0));
    WriteLn('headline=', V.Headline, ' error=', Ord(V.IsError));
    for I := 0 to High(V.Blocks) do
    begin
      S := StringReplace(V.Blocks[I].Text, #13, '', [rfReplaceAll]);
      if Pos(#10, S) > 0 then
        S := Copy(S, 1, Pos(#10, S) - 1);
      if not Base64DecodeText(V.Blocks[I].Data, B) then
        SetLength(B, 0);
      WriteLn('block=', KIND_NAMES[V.Blocks[I].Kind], '|', V.Blocks[I].Title, '|',
        V.Blocks[I].MimeType, '|', V.Blocks[I].Uri, '|', S, '|', Length(B),
        '|', Ord(McpLinkOpenable(V.Blocks[I].Uri)));
    end;
  end
  else
  begin
    WriteLn('usage: studio_mcp_view form <schema> <args> | result <response> <status>');
    Halt(2);
  end;
end.
