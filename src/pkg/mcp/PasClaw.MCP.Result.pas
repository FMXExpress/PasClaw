{
  PasClaw.MCP.Result - pure parser for a JSON-RPC `tools/call` response.

  Both the HTTP and stdio MCP clients used to inline near-identical parsing
  that kept ONLY `result.content[]` blocks of type "text" and discarded the
  rest -- so `structuredContent`, image/resource blocks, and the raw result
  object never reached callers. That flattening makes it impossible to chain
  one MCP tool's real output into the next (a workflow builder needs the image
  URL a generate step returns, which may live in structuredContent or a
  non-text block).

  This unit factors the parse into ONE pure function that yields both the
  flattened text AND the raw `result` object as JSON (`ResultJSON`), so
  structured consumers have an escape hatch. The text keeps every text
  block as it was and adds a line for each other block (what the model
  would otherwise never learn was there); an isError result is an error.
  CapToolResultBlobs bounds what the gateway's MCP route passes on of the
  raw object. Pure string->string functions, unit-testable with no live
  server.
}
unit PasClaw.MCP.Result;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils;

const
  (* What the gateway's /mcp (and /v1/mcp/rpc) passes on of one image's or
     audio clip's data, or an embedded resource's blob: base64 characters.
     A larger one, or one past MCPWireBlobTotal in all, is left out and a
     text block says so (CapToolResultBlobs). *)
  MCPWireBlobMax   = 4 * 1024 * 1024;
  MCPWireBlobTotal = 16 * 1024 * 1024;

{ Parse a JSON-RPC `tools/call` response body.

    ResultText - the result as text, for the model: the text blocks
                 concatenated with line breaks (the historical flattened
                 form; a text-only result reads exactly as it always has),
                 and for each other block a line that says what it was --
                 an image or audio clip by its type and size, an embedded
                 resource by its URI (and its text, when it has one), a
                 resource link by its name and URI. Empty when there are
                 no blocks.
    ResultJSON - the raw `result` object as JSON ('' when absent), so callers
                 can read structuredContent / output URLs / non-text blocks.
    ErrMsg     - set (and Result=False) on a JSON-RPC error, an unparseable
                 body, or an isError result: a tool's own error is an error,
                 its text (or a note when it has none) the message, not an
                 answer that reads like any other.

  Returns True on a successful tool result. }
function ParseToolCallResult(const RespJSON: string;
  out ResultText, ResultJSON, ErrMsg: string): Boolean;

{ The same, for a bare `result` object rather than a JSON-RPC envelope: a
  task's final result arrives inside tasks/get, and a multi-round call has
  already unwrapped its envelope to read resultType. }
function ParseToolCallResultObject(const ResultObjJSON: string;
  out ResultText, ErrMsg: string): Boolean;

(* A tools/call `result` object as the gateway's MCP route passes it on:
   the server's own object -- every content block of every kind, in order,
   structuredContent, isError, _meta -- except that an image's or audio
   clip's `data`, or an embedded resource's `blob`, longer than MaxBlob
   base64 characters, or past MaxTotal of them in the whole result, is
   taken out: that block becomes a text block that says what was left out
   and why, with the left-out block's type, mimeType, uri and size under
   _meta["pasclaw/omitted"]. Returned unchanged when nothing is that big;
   text is never cut. Not an object: returned as it came. *)
function CapToolResultBlobs(const ResultJSON: string;
  MaxBlob: Integer = MCPWireBlobMax; MaxTotal: Integer = MCPWireBlobTotal): string;

{ A size in words: 68 bytes, 3.1 KB, 6.0 MB. }
function MCPSizeText(Bytes: Int64): string;

implementation

uses
  PasClaw.JSON;

function MCPSizeText(Bytes: Int64): string;
var
  Tenths: Int64;
begin
  { tenths by integer sums: no locale's decimal separator }
  if Bytes < 1024 then Exit(Format('%d bytes', [Bytes]));
  if Bytes < 1024 * 1024 then
  begin
    Tenths := (Bytes * 10 + 512) div 1024;
    Result := Format('%d.%d KB', [Tenths div 10, Tenths mod 10]);
  end
  else
  begin
    Tenths := (Bytes * 10 + 512 * 1024) div (1024 * 1024);
    Result := Format('%d.%d MB', [Tenths div 10, Tenths mod 10]);
  end;
end;

{ Bytes a base64 string of this many characters holds (near enough). }
function Base64Bytes(Chars: Int64): Int64;
begin
  Result := (Chars * 3) div 4;
end;

{ The line the model reads for a block that is not text; '' for none. }
function BlockNote(Block: TJsonObject): string;
var
  Kind, Mime, Uri, Name, Desc, Txt: string;
  Res: TJsonObject;
begin
  Result := '';
  Kind := Block.GetStr('type', '');
  if (Kind = 'image') or (Kind = 'audio') then
  begin
    Mime := Block.GetStr('mimeType', '');
    if Mime = '' then Mime := Kind;
    Uri := Block.GetStr('url', '');   { not the protocol's, but some send it }
    if (not Block.Has('data')) and (Uri <> '') then
      Result := Format('[%s: %s]', [Kind, Uri])
    else
      Result := Format('[%s: %s, %s; not shown as text]',
        [Kind, Mime, MCPSizeText(Base64Bytes(Length(Block.GetStr('data', ''))))]);
  end
  else if Kind = 'resource' then
  begin
    Res := Block.ChildObject('resource');
    if Res = nil then Exit('[resource]');
    try
      Uri := Res.GetStr('uri', '');
      Mime := Res.GetStr('mimeType', '');
      if Res.Has('text') then
      begin
        Txt := Res.GetStr('text', '');
        Result := '[resource: ' + Uri + ']';
        if Txt <> '' then Result := Result + sLineBreak + Txt;
      end
      else
      begin
        if Mime = '' then Mime := 'binary';
        Result := Format('[resource: %s, %s, %s; not shown as text]',
          [Uri, Mime, MCPSizeText(Base64Bytes(Length(Res.GetStr('blob', ''))))]);
      end;
    finally
      Res.Free;
    end;
  end
  else if Kind = 'resource_link' then
  begin
    Uri := Block.GetStr('uri', '');
    Name := Block.GetStr('name', '');
    Desc := Block.GetStr('description', '');
    if (Name <> '') and (Name <> Uri) then Result := '[link: ' + Name + ' ' + Uri + ']'
    else Result := '[link: ' + Uri + ']';
    if Desc <> '' then Result := Result + ' ' + Desc;
  end
  else if Kind <> '' then
    Result := '[' + Kind + ' block]';
end;

function TextOfResult(ResultObj: TJsonObject; out ResultText, ErrMsg: string): Boolean;
var
  Block: TJsonObject;
  ContentArr: TJsonArray;
  i: Integer;
  Line: string;
begin
  Result := False;
  ResultText := '';
  ErrMsg := '';
  ContentArr := ResultObj.ChildArray('content');
  if ContentArr <> nil then
  try
    for i := 0 to ContentArr.Count - 1 do
    begin
      Block := ContentArr.ItemObject(i);
      if Block = nil then Continue;
      try
        if Block.GetStr('type', '') = 'text' then
          Line := Block.GetStr('text', '')
        else
          Line := BlockNote(Block);
        if (Line = '') and (Block.GetStr('type', '') <> 'text') then Continue;
        if ResultText <> '' then ResultText := ResultText + sLineBreak;
        ResultText := ResultText + Line;
      finally
        Block.Free;
      end;
    end;
  finally
    ContentArr.Free;
  end;

  (* isError: the tool's own failure. Its text used to come back as the
     answer, so the model (and a workflow) read "the backend is down" as
     data; now it is the error, the way any other failed call is. *)
  if ResultObj.GetBool('isError', False) then
  begin
    if Trim(ResultText) <> '' then ErrMsg := ResultText
    else ErrMsg := 'tool reported error (no text content)';
    Exit;
  end;
  Result := True;
end;

function CapToolResultBlobs(const ResultJSON: string;
  MaxBlob: Integer; MaxTotal: Integer): string;
var
  Obj, Block, Res, Note, Meta, Omit: TJsonObject;
  Arr, NewArr: TJsonArray;
  i: Integer;
  Total, Len: Int64;
  Kind, Field, Mime, Uri, Why: string;
  Changed: Boolean;
begin
  Result := ResultJSON;
  { nothing in it can be over either cap }
  if Length(ResultJSON) <= MaxBlob then Exit;
  Obj := JsonTryParse(ResultJSON);
  if Obj = nil then Exit;
  try
    Arr := Obj.ChildArray('content');
    if Arr = nil then Exit;
    NewArr := TJsonArray.Create;
    try
      Total := 0;
      Changed := False;
      for i := 0 to Arr.Count - 1 do
      begin
        Block := Arr.ItemObject(i);
        if Block = nil then
        begin
          NewArr.AddRaw(Arr.ItemRaw(i, 'null'));
          Continue;
        end;
        try
          Kind := Block.GetStr('type', '');
          Len := 0; Mime := ''; Uri := ''; Field := '';
          if (Kind = 'image') or (Kind = 'audio') then
          begin
            Field := 'data';
            Len := Length(Block.GetStr('data', ''));
            Mime := Block.GetStr('mimeType', '');
          end
          else if Kind = 'resource' then
          begin
            Res := Block.ChildObject('resource');
            if Res <> nil then
            try
              if Res.Has('blob') then
              begin
                Field := 'blob';
                Len := Length(Res.GetStr('blob', ''));
              end;
              Mime := Res.GetStr('mimeType', '');
              Uri := Res.GetStr('uri', '');
            finally
              Res.Free;
            end;
          end;
          Why := '';
          if (Field <> '') and (Len > MaxBlob) then
            Why := Format('larger than the %s this route passes on for one block',
                          [MCPSizeText(Base64Bytes(MaxBlob))])
          else if (Field <> '') and (Total + Len > MaxTotal) then
            Why := Format('past the %s this route passes on for one result',
                          [MCPSizeText(Base64Bytes(MaxTotal))]);
          if Why = '' then
          begin
            Inc(Total, Len);
            NewArr.AddRaw(Arr.ItemRaw(i, 'null'));
            Continue;
          end;
          Changed := True;
          if Mime = '' then Mime := Kind;
          Note := TJsonObject.Create;
          Note.PutStr('type', 'text');
          if Uri <> '' then
            Note.PutStr('text', Format('[%s %s (%s, %s) left out: %s]',
              [Kind, Uri, Mime, MCPSizeText(Base64Bytes(Len)), Why]))
          else
            Note.PutStr('text', Format('[%s (%s, %s) left out: %s]',
              [Kind, Mime, MCPSizeText(Base64Bytes(Len)), Why]));
          Omit := TJsonObject.Create;
          Omit.PutStr('type', Kind);
          Omit.PutStr('mimeType', Mime);
          if Uri <> '' then Omit.PutStr('uri', Uri);
          Omit.PutInt('bytes', Base64Bytes(Len));
          Meta := TJsonObject.Create;
          Meta.PutObject('pasclaw/omitted', Omit);
          Note.PutObject('_meta', Meta);
          NewArr.AddObject(Note);
        finally
          Block.Free;
        end;
      end;
      if Changed then
      begin
        Obj.PutRaw('content', NewArr.ToJSON);
        Result := Obj.ToJSON;
      end;
    finally
      NewArr.Free;
      Arr.Free;
    end;
  finally
    Obj.Free;
  end;
end;

function ParseToolCallResultObject(const ResultObjJSON: string;
  out ResultText, ErrMsg: string): Boolean;
var
  ResultObj: TJsonObject;
begin
  Result := False;
  ResultText := '';
  ErrMsg := '';
  ResultObj := JsonTryParse(ResultObjJSON);
  if ResultObj = nil then
  begin
    ErrMsg := 'tools/call result is not an object';
    Exit;
  end;
  try
    Result := TextOfResult(ResultObj, ResultText, ErrMsg);
  finally
    ResultObj.Free;
  end;
end;

function ParseToolCallResult(const RespJSON: string;
  out ResultText, ResultJSON, ErrMsg: string): Boolean;
var
  RespObj, ResultObj: TJsonObject;
begin
  Result := False;
  ResultText := '';
  ResultJSON := '';
  ErrMsg := '';

  try
    RespObj := TJsonObject.Parse(RespJSON);
  except
    on E: Exception do
    begin
      ErrMsg := 'unparseable tools/call response: ' + E.Message;
      Exit;
    end;
  end;
  if RespObj = nil then
  begin
    ErrMsg := 'unparseable tools/call response';
    Exit;
  end;
  try
    if RespObj.Has('error') then
    begin
      ErrMsg := 'tools/call error';
      Exit;
    end;
    ResultObj := RespObj.ChildObject('result');
    if ResultObj = nil then
    begin
      ErrMsg := 'tools/call response has no result';
      Exit;
    end;
    try
      { The whole result object, verbatim, is the structured escape hatch. }
      ResultJSON := ResultObj.ToJSON;
      Result := TextOfResult(ResultObj, ResultText, ErrMsg);
    finally
      ResultObj.Free;
    end;
  finally
    RespObj.Free;
  end;
end;

end.
