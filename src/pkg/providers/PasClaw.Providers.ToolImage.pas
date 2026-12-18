(*
  PasClaw.Providers.ToolImage - a picture a tool returned, for the model.

  A tool's result is text (TMessage.Content), and until now no tool had a
  picture to give the model. screen_capture does. Rather than put a
  megabyte of base64 into the conversation -- where the session file, the
  compactor and the token counts would all carry it for ever -- the tool
  saves the PNG to a file and ends its result with one marker line:

      [[pasclaw-image:/home/me/.pasclaw/screen-captures/shot-0001.png]]

  When a provider builds a request it asks ToolImagesToSend which tool
  results carry a picture, and sends those as real image content. Only
  the most recent ToolImageKeep pictures go out: an older screenshot is
  stale, and each one costs its size again on every request.

  The marker is honoured ONLY for a file inside the one directory the
  capturing tool registered (SetToolImageDir), with a plain shot-*.png
  name, that is a PNG no larger than ToolImageMaxBytes. Text that merely
  looks like a marker -- a web page a tool fetched, a file it read --
  names nothing the model was not already sent, and cannot make a
  provider read some other file off the disk. With no directory
  registered (computer use is off) nothing is ever attached.

  Which providers send the picture: Anthropic (as an image block inside
  the tool_result) and the OpenAI Chat Completions shape (as a user
  message with an image_url after the tool results, the only place that
  API accepts a picture). Others still get the text, which says where the
  file is and how large the picture is.
*)
unit PasClaw.Providers.ToolImage;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Providers.Types;

const
  ToolImageMarkerOpen  = '[[pasclaw-image:';
  ToolImageMarkerClose = ']]';
  ToolImageKeep        = 2;                  { pictures sent per request }
  ToolImageMaxBytes    = 4 * 1024 * 1024;    { a larger file is not sent }

type
  TToolImage = record
    Index: Integer;    { index into the messages }
    Mime:  string;     { image/png }
    Data:  string;     { base64 }
  end;
  TToolImageArray = array of TToolImage;

{ The one directory a marker may name a file in. '' forgets it. }
procedure SetToolImageDir(const Dir: string);
function  ToolImageDir: string;

{ The marker line for a file, to end a tool's result with. }
function ToolImageMarker(const FileName: string): string;

{ The file a result's marker names; '' when it has none. No checks. }
function ToolImageMarkerPath(const Content: string): string;

{ The pictures to send with these messages: the last ToolImageKeep tool
  results whose marker names a file that passes every check, oldest
  first. }
function ToolImagesToSend(const Messages: array of TMessage): TToolImageArray;

{ The picture for message Index in what ToolImagesToSend gave back; -1
  when it has none. }
function ToolImageFor(const Images: TToolImageArray; Index: Integer): Integer;

implementation

uses
  SyncObjs,
  PasClaw.Crypto.HMAC;   { BytesToBase64 }

var
  GLock: TCriticalSection = nil;
  GDir: string = '';

procedure SetToolImageDir(const Dir: string);
begin
  GLock.Enter;
  try
    if Dir = '' then GDir := ''
    else GDir := IncludeTrailingPathDelimiter(ExpandFileName(Dir));
  finally
    GLock.Leave;
  end;
end;

function ToolImageDir: string;
begin
  GLock.Enter;
  try
    Result := GDir;
  finally
    GLock.Leave;
  end;
end;

function ToolImageMarker(const FileName: string): string;
begin
  Result := ToolImageMarkerOpen + FileName + ToolImageMarkerClose;
end;

function ToolImageMarkerPath(const Content: string): string;
var
  P, Q: Integer;
  Rest: string;
begin
  Result := '';
  { the last marker in the text: the tool writes it as the final line }
  P := 0;
  Q := Pos(ToolImageMarkerOpen, Content);
  while Q > 0 do
  begin
    P := Q;
    Rest := Copy(Content, P + 1, MaxInt);
    Q := Pos(ToolImageMarkerOpen, Rest);
    if Q > 0 then Q := Q + P;
  end;
  if P = 0 then Exit;
  Rest := Copy(Content, P + Length(ToolImageMarkerOpen), MaxInt);
  Q := Pos(ToolImageMarkerClose, Rest);
  if Q <= 1 then Exit;
  Result := Copy(Rest, 1, Q - 1);
  if (Pos(#10, Result) > 0) or (Pos(#13, Result) > 0) then Result := '';
end;

(* May this file be sent? It must be inside the registered directory
   itself (not a subdirectory, not reached with ".."), be named
   shot-<letters, digits, dashes>.png, and start with a PNG's signature. *)
function LoadAllowedImage(const Path: string; out Data: string): Boolean;
const
  Magic: array[0..7] of Byte = ($89, $50, $4E, $47, $0D, $0A, $1A, $0A);
var
  Dir, Full, Base: string;
  F: TFileStream;
  Bytes: TBytes;
  i: Integer;
begin
  Result := False;
  Data := '';
  Dir := ToolImageDir;
  if (Dir = '') or (Path = '') then Exit;
  Full := ExpandFileName(Path);
  if ExtractFilePath(Full) <> Dir then Exit;
  Base := ExtractFileName(Full);
  if (Length(Base) < 10) or (Copy(Base, 1, 5) <> 'shot-') or
     (Copy(Base, Length(Base) - 3, 4) <> '.png') then Exit;
  for i := 6 to Length(Base) - 4 do
    if not CharInSet(Base[i], ['0'..'9', 'a'..'z', 'A'..'Z', '-']) then Exit;
  if not FileExists(Full) then Exit;
  try
    F := TFileStream.Create(Full, fmOpenRead or fmShareDenyNone);
    try
      if (F.Size < 24) or (F.Size > ToolImageMaxBytes) then Exit;
      SetLength(Bytes, F.Size);
      F.ReadBuffer(Bytes[0], F.Size);
    finally
      F.Free;
    end;
  except
    Exit;
  end;
  for i := 0 to 7 do
    if Bytes[i] <> Magic[i] then Exit;
  Data := BytesToBase64(Bytes);
  Result := Data <> '';
end;

function ToolImagesToSend(const Messages: array of TMessage): TToolImageArray;
var
  i, N, k: Integer;
  Path, Data: string;
  Rev: TToolImageArray;
begin
  Result := nil;
  if ToolImageDir = '' then Exit;
  Rev := nil;
  N := 0;
  for i := High(Messages) downto 0 do
  begin
    if N >= ToolImageKeep then Break;
    if Messages[i].Role <> mrTool then Continue;
    Path := ToolImageMarkerPath(Messages[i].Content);
    if Path = '' then Continue;
    if not LoadAllowedImage(Path, Data) then Continue;
    SetLength(Rev, N + 1);
    Rev[N].Index := i;
    Rev[N].Mime := 'image/png';
    Rev[N].Data := Data;
    Inc(N);
  end;
  SetLength(Result, N);
  for k := 0 to N - 1 do Result[k] := Rev[N - 1 - k];
end;

function ToolImageFor(const Images: TToolImageArray; Index: Integer): Integer;
var
  i: Integer;
begin
  for i := 0 to High(Images) do
    if Images[i].Index = Index then Exit(i);
  Result := -1;
end;

initialization
  GLock := TCriticalSection.Create;

finalization
  FreeAndNil(GLock);

end.
